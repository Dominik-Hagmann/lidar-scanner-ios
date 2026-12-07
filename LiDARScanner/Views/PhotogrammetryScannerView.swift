import QuickLook
import RealityKit
import SwiftUI
import UIKit

struct PhotogrammetryScannerView: View {
    @ObservedObject var model: PhotogrammetryModel
    @ObservedObject private var torch = TorchService.shared
    @ObservedObject private var language = LanguageManager.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var archive = false
    @State private var details = false
    @State private var showCredits = false
    @State private var showModelPreview = false
    @State private var expandPointCloudOverlay = false
    private let mint = Color(red: 0.38, green: 0.93, blue: 0.76)

    var body: some View {
        ZStack {
            Color(red: 0.035, green: 0.055, blue: 0.07).ignoresSafeArea()

            if model.current == nil, let session = model.captureSession {
                ObjectCaptureView(session: session)
                    .hideObjectReticle(model.captureMode == .area)
                    .ignoresSafeArea()
                LinearGradient(
                    colors: [.black.opacity(0.7), .clear, .black.opacity(0.45)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }

            VStack(spacing: 14) {
                header

                if model.current == nil,
                   let session = model.captureSession,
                   session.state == .ready,
                   !model.isRecording,
                   !model.isReconstructing {
                    Picker(L("Capture Type"), selection: $model.captureMode) {
                        ForEach(PhotogrammetryCaptureMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(4)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }

                HStack(spacing: 10) {
                    Image(systemName: model.isRecording ? "record.circle" : (model.isReconstructing ? "cube.transparent" : "camera.viewfinder"))
                        .foregroundStyle(model.isRecording ? .red : mint)
                    Text(model.status)
                        .font(.subheadline)
                    Spacer(minLength: 0)
                }
                .padding(12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))

                if model.isRecording, let feedbackText = model.feedbackBannerText {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.amberAccent)
                        Text(feedbackText)
                            .font(.caption.weight(.medium))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }

                if model.current == nil,
                   let session = model.captureSession,
                   session.state == .capturing,
                   model.showPointCloudOverlay {
                    pointCloudGuidanceCard(session: session)
                }

                Spacer()

                if model.current == nil, model.captureSession == nil {
                    centerPlaceholder
                } else if model.current != nil {
                    if let p = model.current, p.hasModel, !model.isReconstructing {
                        Button {
                            showModelPreview = true
                        } label: {
                            VStack(spacing: 16) {
                                Image(systemName: "cube.transparent")
                                    .font(.system(size: 72, weight: .ultraLight))
                                Text(L("View 3D Model"))
                                    .font(.headline)
                            }
                            .padding(32)
                        }
                        .disabled(model.isBusy)
                    } else if model.isReconstructing {
                        ProgressView()
                            .controlSize(.large)
                    }
                } else if let session = model.captureSession {
                    HStack {
                        Spacer()
                        VStack(spacing: 12) {
                            if torch.isAvailable {
                                Button { torch.toggle() } label: {
                                    Image(systemName: torch.isOn ? "flashlight.on.fill" : "flashlight.off.fill")
                                        .font(.title3)
                                        .foregroundStyle(torch.isOn ? .yellow : .white)
                                        .frame(width: 48, height: 48)
                                        .background(.ultraThinMaterial, in: Circle())
                                }
                                .accessibilityLabel(L(torch.isOn ? "Turn Off Torch" : "Turn On Torch"))
                            }

                            if session.state == .capturing {
                                Button {
                                    model.showPointCloudOverlay.toggle()
                                } label: {
                                    Image(systemName: model.showPointCloudOverlay ? "cube.transparent.fill" : "cube.transparent")
                                        .font(.title3)
                                        .foregroundStyle(model.showPointCloudOverlay ? mint : .white)
                                        .frame(width: 48, height: 48)
                                        .background(.ultraThinMaterial, in: Circle())
                                }
                                .accessibilityLabel(L(model.showPointCloudOverlay ? "Hide Coverage Guide" : "Show Coverage Guide"))
                            }
                        }
                    }
                }

                Spacer()
            }
            .padding(20)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { controls }
        .task { model.enterMode() }
        .onChange(of: scenePhase) { _, value in
            model.sceneChanged(value)
        }
        .onDisappear { torch.turnOff() }
        .sheet(isPresented: $archive) { PhotogrammetryArchiveView(model: model) }
        .sheet(isPresented: $details) { PhotogrammetryDetailsView(model: model) }
        .sheet(isPresented: $showCredits) { CreditsSheet() }
        .sheet(isPresented: $showModelPreview) {
            if let p = model.current, p.hasModel {
                USDZQuickLookSheet(url: p.modelURL, title: p.title)
            }
        }
        .sheet(item: $model.sharing) { ShareSheet(urls: $0.urls) }
        .alert(
            L("LiDAR Scanner"),
            isPresented: Binding(
                get: { model.errorMessage != nil && !details && !archive },
                set: { if !$0 { model.errorMessage = nil } }
            )
        ) {
            Button(L("OK")) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(L("Photogrammetry")).font(.title3.bold())
                Text(L("Apple Object Capture · USDZ")).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                model.refreshArchive()
                archive = true
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 44, height: 44)
                    .background(.ultraThinMaterial, in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel(L("Saved Scans"))
            .disabled(model.isBusy || model.isRecording || model.isReconstructing)

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showCredits = true
            } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 44, height: 44)
                    .background(.ultraThinMaterial, in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel(L("Project & Credits"))
            .disabled(model.isBusy || model.isRecording || model.isReconstructing)
        }
    }

    private func pointCloudGuidanceCard(session: ObjectCaptureSession) -> some View {
        VStack(spacing: 6) {
            HStack {
                Label(L("Coverage & Shot Locations"), systemImage: "camera.metering.multispot")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(mint)
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        expandPointCloudOverlay.toggle()
                    }
                } label: {
                    Image(systemName: expandPointCloudOverlay ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(6)
                }
                .accessibilityLabel(L(expandPointCloudOverlay ? "Compact View" : "Expand View"))
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)

            ObjectCapturePointCloudView(session: session)
                .showShotLocations(true)
                .frame(height: expandPointCloudOverlay ? 240 : 120)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder
    private var centerPlaceholder: some View {
        if model.cameraDenied {
            Button(L("Open Settings")) {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)
        } else if !model.isSupported {
            VStack(spacing: 14) {
                Image(systemName: "camera.viewfinder")
                    .font(.system(size: 64, weight: .ultraLight))
                    .foregroundStyle(mint)
                Text(L("Photogrammetry Unavailable"))
                    .font(.title3.bold())
                Text(L("Apple Object Capture requires a LiDAR-equipped iPhone or iPad on iOS 17 or later. Saved scans can still be viewed in the archive."))
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
            .padding(24)
        } else if model.startFailed {
            Button {
                model.retryCamera()
            } label: {
                Label(L("Retry Camera"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
            .tint(mint)
            .foregroundStyle(.black)
        } else {
            Image(systemName: "viewfinder")
                .font(.system(size: 72, weight: .ultraLight))
                .foregroundStyle(mint)
        }
    }

    private var controls: some View {
        VStack(spacing: 14) {
            if let p = model.current {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(p.displayShotCount.formatted())
                            .font(.system(size: 32, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                        Text(L("SAVED PHOTOS"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(L("Details"), systemImage: "info.circle") { details = true }
                }

                if model.isReconstructing {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: model.reconstructionProgress)
                        Text(model.reconstructionStageText.isEmpty ? L("Building 3D model…") : model.reconstructionStageText)
                            .font(.caption)
                        Text(L("Keep the app open. All captured photos stay saved on this device."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Button(L("Cancel Processing"), systemImage: "xmark.circle") {
                        model.cancelReconstruction()
                    }
                    .buttonStyle(.bordered)
                } else {
                    if p.hasModel {
                        Button {
                            showModelPreview = true
                        } label: {
                            Label(L("View 3D Model"), systemImage: "cube.transparent")
                                .frame(maxWidth: .infinity, minHeight: 46)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(mint)
                        .foregroundStyle(.black)
                    } else if p.displayShotCount >= 3 {
                        Button {
                            model.reconstruct(p)
                        } label: {
                            Label(L("Build 3D Model"), systemImage: "cube.fill")
                                .frame(maxWidth: .infinity, minHeight: 46)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(mint)
                        .foregroundStyle(.black)
                    } else {
                        Text(L("This capture has too few photos for 3D reconstruction. You can still export the saved photos or start a new scan."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    HStack(alignment: .center) {
                        Button {
                            model.newCapture()
                        } label: {
                            Label(L("New Scan"), systemImage: "plus")
                                .font(.subheadline.weight(.medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)
                                .contentShape(Capsule())
                        }
                        Spacer()
                        Menu {
                            Section {
                                Button(L("Share 3D Model (USDZ)"), systemImage: "cube.transparent") {
                                    model.share(.model)
                                }
                                .disabled(!p.hasModel)
                                Button(L("Export Images (ZIP)"), systemImage: "photo.on.rectangle.angled") {
                                    model.share(.images)
                                }
                                .disabled(!p.hasImages)
                                Button(L("Export Capture (ZIP)"), systemImage: "archivebox") {
                                    model.share(.capture)
                                }
                                .disabled(!p.hasImages && !p.hasModel)
                            }
                        } label: {
                            ShareActionButtonLabel(isBusy: model.isBusy, tint: mint)
                        }
                        .disabled(model.isBusy)
                    }
                    .padding(.top, 4)
                }
            } else if let session = model.captureSession {
                let liveState = session.state
                switch liveState {
                case .initializing:
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(L("Preparing camera…"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .frame(minHeight: 46)

                case .ready:
                    Text(model.captureMode.subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if session.cameraTracking != .normal {
                        Text(L("Move the device slowly to initialize tracking."))
                            .font(.caption)
                            .foregroundStyle(.amberAccent)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Button {
                        model.beginCaptureFlow()
                    } label: {
                        Label(
                            model.captureMode == .object ? L("Start Detection") : L("Start Capture"),
                            systemImage: "record.circle"
                        )
                        .frame(maxWidth: .infinity, minHeight: 46)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(mint)
                    .foregroundStyle(.black)

                case .detecting:
                    HStack(spacing: 12) {
                        Button {
                            model.resetDetection()
                        } label: {
                            Label(L("Reset Box"), systemImage: "arrow.counterclockwise")
                                .frame(maxWidth: .infinity, minHeight: 46)
                        }
                        .buttonStyle(.bordered)

                        Button {
                            model.beginCaptureFlow()
                        } label: {
                            Label(L("Start Capture"), systemImage: "camera.fill")
                                .frame(maxWidth: .infinity, minHeight: 46)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(mint)
                        .foregroundStyle(.black)
                    }

                case .capturing:
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(model.numberOfShotsTaken) / \(model.maxInputImages)")
                                .font(.system(size: 28, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                            Text(L("SAVED PHOTOS"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle(L("Auto"), isOn: $model.isAutoCaptureEnabled)
                            .labelsHidden()
                            .tint(mint)
                        Text(L("Auto"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }

                    if model.userCompletedScanPass && model.captureMode == .object {
                        HStack(spacing: 10) {
                            Button {
                                model.beginAdditionalPass(afterFlip: false)
                            } label: {
                                Label(L("New Pass"), systemImage: "arrow.triangle.2.circlepath")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)

                            Button {
                                model.beginAdditionalPass(afterFlip: true)
                            } label: {
                                Label(L("Flip Object"), systemImage: "rotate.3d")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            model.cancelCapture()
                        } label: {
                            Image(systemName: "xmark")
                                .frame(width: 46, height: 46)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel(L("Cancel"))

                        Button {
                            model.requestManualShot()
                        } label: {
                            Image(systemName: "camera.fill")
                                .frame(width: 56, height: 46)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!model.canRequestImageCapture)
                        .accessibilityLabel(L("Take Photo"))

                        Button {
                            model.finishCapture()
                        } label: {
                            Label(L("Finish"), systemImage: "stop.fill")
                                .frame(maxWidth: .infinity, minHeight: 46)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(mint)
                        .foregroundStyle(.black)
                        .disabled(model.numberOfShotsTaken == 0)
                    }

                case .finishing:
                    ProgressView(L("Finalizing captured photos…"))
                        .frame(maxWidth: .infinity, minHeight: 46)

                default:
                    Text(model.status)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if model.startFailed {
                Button {
                    model.retryCamera()
                } label: {
                    Label(L("Retry Camera"), systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity, minHeight: 46)
                }
                .buttonStyle(.borderedProminent)
                .tint(mint)
                .foregroundStyle(.black)
            } else {
                Text(model.isSupported ? model.status : L("Open the archive to inspect saved scans or switch capture modes above."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 24)
        .frame(maxWidth: 680)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial, in: UnevenRoundedRectangle(topLeadingRadius: 28, topTrailingRadius: 28))
    }
}

private extension ShapeStyle where Self == Color {
    static var amberAccent: Color {
        Color(red: 1.0, green: 0.78, blue: 0.16)
    }
}

struct USDZQuickLookSheet: View {
    let url: URL
    let title: String
    @ObservedObject private var language = LanguageManager.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            QuickLookPreviewController(url: url)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L("Done")) { dismiss() }
                    }
                }
        }
    }
}

private struct QuickLookPreviewController: UIViewControllerRepresentable {
    let url: URL

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            url as NSURL
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}
}

struct PhotogrammetryDetailsView: View {
    @ObservedObject var model: PhotogrammetryModel
    @ObservedObject private var language = LanguageManager.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let p = model.current {
                    Section(L("Current State")) {
                        LabeledContent(L("Status"), value: p.phase.title)
                        LabeledContent(L("Capture Type"), value: p.captureMode.title)
                        LabeledContent(L("Saved Photos"), value: "\(p.displayShotCount)")
                        LabeledContent(L("Scan Passes"), value: "\(p.passCount)")
                        if p.processingSeconds > 0 {
                            LabeledContent(L("Recorded Processing Time"), value: "\(Int(p.processingSeconds)) s")
                        }
                        LabeledContent(L("3D Model (USDZ)"), value: p.hasModel ? L("Ready") : L("Not built"))
                    }
                    Section(L("What Happened")) {
                        Text(L("All captured photos (including embedded LiDAR depth and orientation metadata) stay saved on this device even after USDZ reconstruction completes."))
                        if let loc = p.location {
                            LabeledContent(L("GNSS Location"), value: loc.formattedCoordinates)
                            if loc.isValidCoordinate {
                                ScanLocationMapCard(location: loc, title: p.title)
                                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                            }
                        }
                        if let issue = p.lastIssue {
                            Text(issue).textSelection(.enabled)
                        }
                    }
                    Section {
                        Button(L("Export Images (ZIP)"), systemImage: "photo.on.rectangle.angled") {
                            model.share(.images)
                        }
                        .disabled(!p.hasImages)
                        Button(L("Export Capture (ZIP)"), systemImage: "archivebox") {
                            model.share(.capture)
                        }
                        .disabled(!p.hasImages && !p.hasModel)
                    }
                    .disabled(model.isBusy || model.isRecording || model.isReconstructing)
                }
            }
            .navigationTitle(L("Scan Details"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("Done")) { dismiss() }
                }
            }
            .sheet(item: $model.sharing) { ShareSheet(urls: $0.urls) }
        }
    }
}

private struct PhotogrammetryArchiveView: View {
    @ObservedObject var model: PhotogrammetryModel
    @ObservedObject private var language = LanguageManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var deleting: PhotogrammetryProject?
    @State private var archiveSharing: SharedFiles?

    var body: some View {
        NavigationStack {
            List {
                if model.archive.isEmpty {
                    ContentUnavailableView(L("No Scans Yet"), systemImage: "camera.viewfinder")
                }
                ForEach(model.archive) { project in
                    HStack(alignment: .top, spacing: 12) {
                        PhotogrammetryThumbnailView(project: project)

                        Button {
                            model.open(project)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(project.title).font(.headline)
                                HStack(spacing: 6) {
                                    Text(project.captureMode.title)
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.mint.opacity(0.2), in: Capsule())
                                        .foregroundStyle(.mint)
                                    Text(project.phase.title)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                if let loc = project.location {
                                    Label(loc.formattedCoordinates, systemImage: "location.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Text(L("Saved photos: %lld", Int64(project.displayShotCount)))
                                    .font(.caption)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if project.hasImages {
                            Button {
                                model.exportImages(for: project) { url in
                                    archiveSharing = SharedFiles(urls: [url])
                                }
                            } label: {
                                Image(systemName: "photo.on.rectangle.angled")
                                    .frame(width: 36, height: 36)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(L("Export Images (ZIP)"))
                        }
                    }
                    .padding(.vertical, 6)
                    .swipeActions(edge: .trailing) {
                        Button(L("Delete"), role: .destructive) {
                            deleting = project
                        }
                    }
                }
            }
            .navigationTitle(L("Photogrammetry Scans"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("Done")) { dismiss() }
                }
            }
            .sheet(item: $archiveSharing) { ShareSheet(urls: $0.urls) }
            .alert(
                L("Delete Scan?"),
                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
            ) {
                Button(L("Cancel"), role: .cancel) { deleting = nil }
                Button(L("Delete"), role: .destructive) {
                    if let deleting { model.delete(deleting) }
                    deleting = nil
                }
            } message: {
                Text(L("The captured photos and 3D model will be removed from this device."))
            }
        }
    }
}

private struct PhotogrammetryThumbnailView: View {
    let project: PhotogrammetryProject
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.white.opacity(0.08))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "camera.viewfinder")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 88, height: 64)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: "\(project.id.uuidString)-\(project.updatedAt.timeIntervalSince1970)") {
            let previewURL = project.previewImageURL
            let fallbackURL = project.imageURLs.first
            let loaded = await Task.detached(priority: .utility) { () -> UIImage? in
                if FileManager.default.fileExists(atPath: previewURL.path),
                   let img = UIImage(contentsOfFile: previewURL.path) {
                    return img
                }
                if let fallbackURL,
                   let img = UIImage(contentsOfFile: fallbackURL.path) {
                    return img
                }
                return nil
            }.value
            image = loaded
        }
    }
}
