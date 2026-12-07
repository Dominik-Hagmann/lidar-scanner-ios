import ARKit
import AVFoundation
import Combine
import CoreImage
import SwiftUI

/// ARSession and published state live on the main queue. File I/O, seed-cloud
/// access and the native engine share one serial worker; no two trainers coexist.
final class GaussianModel: NSObject, ObservableObject, ARSessionDelegate {
    let session = ARSession()
    @Published private(set) var current: GaussianProject?
    @Published private(set) var archive: [GaussianProject] = []
    @Published private(set) var isRecording = false
    @Published private(set) var isBusy = false
    @Published private(set) var processingActive = false
    @Published private(set) var cameraReady = false
    @Published private(set) var trackingNormal = false
    @Published private(set) var cameraDenied = false
    @Published private(set) var status = LanguageManager.string("Move slowly around your subject.")
    @Published var errorMessage: String?
    @Published var sharing: SharedFiles?
    let supported = ARWorldTrackingConfiguration.isSupported && ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)

    private let worker = DispatchQueue(label: "LiDARScanner.gaussian", qos: .userInitiated)
    private let stop = GaussianStopSignal()
    private var store: GaussianStore?
    private var seed: OpaquePointer?
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var frameInFlight = false
    private var lastTime: Double = -Double.infinity
    private var lastPose: simd_float4x4?
    private var foreground = true
    private var memoryObserver: NSObjectProtocol?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var statusPhrase = L10nPhrase("Move slowly around your subject.")
    private var statusFromProject = false
    private var cancellables: Set<AnyCancellable> = []
    private var meshAnchors: [UUID: ARMeshAnchor] = [:]
    private var meshChunkVersions: [UUID: Int] = [:]
    private var meshReconstructionActive = false
    private var lastMeshPublishTime: TimeInterval = 0
    @Published private(set) var meshVersion = 0
    private let coverageTracker = PhotoCoverageTracker()
    @Published private(set) var coverageSnapshot: PhotoCoverageSnapshot = .empty
    @Published private(set) var meshCoveredRatio: Double = 0

    override init() {
        super.init()
        session.delegate = self; session.delegateQueue = .main
        memoryObserver = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                if self.isRecording { self.finish(reason: "memory_warning", process: false) }
                else if self.isBusy { self.stop.set("memory_warning") }
            }
        LanguageManager.shared.$selection
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshLocalizedText()
            }
            .store(in: &cancellables)
        refreshArchive()
    }

    private func setStatus(_ key: String) {
        statusFromProject = false
        statusPhrase = L10nPhrase(key)
        status = statusPhrase.localized
    }

    private func refreshLocalizedText() {
        if statusFromProject, let project = current {
            status = [.paused, .captured].contains(project.phase) ? (project.issueDescription ?? project.phase.title) : project.phase.title
        } else {
            status = statusPhrase.localized
        }
        objectWillChange.send()
    }
    deinit {
        if let memoryObserver { NotificationCenter.default.removeObserver(memoryObserver) }
        session.pause()
        TorchService.shared.turnOff()
        if let seed { pc_destroy(seed) }
    }

    func prepare() {
        guard foreground, current == nil, !cameraReady else { return }
        guard supported else {
            setStatus("Scanning requires an iPhone or iPad with a LiDAR sensor. The Simulator cannot capture a scene.")
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: startCamera()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] allowed in
                DispatchQueue.main.async {
                    if allowed { self?.startCamera() } else { self?.cameraDenied = true; self?.setStatus("Please allow camera access in the device settings.") }
                }
            }
        default: cameraDenied = true; setStatus("Please allow camera access in the device settings.")
        }
    }
    private func makeConfiguration(meshReconstruction: Bool) -> ARWorldTrackingConfiguration {
        let configuration = ARWorldTrackingConfiguration()
        configuration.frameSemantics = [.sceneDepth]
        if meshReconstruction, ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            configuration.sceneReconstruction = .mesh
        }
        configuration.worldAlignment = .gravity
        configuration.isLightEstimationEnabled = false
        return configuration
    }

    private func startCamera() {
        guard foreground, current == nil else { return }
        meshAnchors.removeAll()
        meshChunkVersions.removeAll()
        meshReconstructionActive = false
        meshVersion += 1
        let configuration = makeConfiguration(meshReconstruction: false)
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        cameraReady = true; cameraDenied = false
        setStatus("Detecting surroundings…")
    }

    func begin() {
        guard !isBusy, !isRecording, current == nil else { return }
        guard supported else {
            errorMessage = LanguageManager.string("Scanning requires an iPhone or iPad with a LiDAR sensor. The Simulator cannot capture a scene.")
            return
        }
        guard !cameraDenied else {
            setStatus("Please allow camera access in the device settings.")
            return
        }
        guard cameraReady else {
            prepare()
            return
        }
        guard trackingNormal else {
            setStatus("Detecting surroundings…")
            return
        }
        isBusy = true; setStatus("Starting capture…"); lastPose = nil; lastTime = -Double.infinity
        meshAnchors.removeAll()
        meshChunkVersions.removeAll()
        meshReconstructionActive = false
        meshVersion += 1
        coverageTracker.reset()
        coverageSnapshot = .empty
        meshCoveredRatio = 0
        LocationService.shared.startUpdating()
        let now = Date()
        var project = GaussianProject(id: UUID(), startedAt: now, updatedAt: now,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            device: Self.deviceIdentifier(), operatingSystem: UIDevice.current.systemVersion)
        project.location = LocationService.shared.currentLocation
        worker.async {
            do {
                if let seed = self.seed { pc_destroy(seed) }
                self.seed = pc_create(GaussianCapture.seedConfiguration())
                guard self.seed != nil else { throw GaussianError.message(LanguageManager.string("Could not allocate point-cloud memory.")) }
                self.store = try GaussianStore(project: project)
                DispatchQueue.main.async {
                    self.current = project; self.isBusy = false
                    if self.foreground {
                        self.isRecording = true; UIApplication.shared.isIdleTimerDisabled = true
                        if !self.meshReconstructionActive && ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
                            self.meshReconstructionActive = true
                            self.session.run(self.makeConfiguration(meshReconstruction: true), options: [])
                        }
                        self.setStatus("Move slowly around your subject. Tap Finish when you have covered it.")
                    } else {
                        self.finish(reason: "app_background", process: false)
                    }
                }
            } catch { self.fail(error) }
        }
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        if case .normal = frame.camera.trackingState { trackingNormal = true } else { trackingNormal = false }
        if current == nil && !isBusy {
            let key = trackingNormal ? "Tracking stable" : "Detecting surroundings…"
            if statusPhrase.key != key || statusFromProject { setStatus(key) }
        }
        guard isRecording else { return }
        if case .limited(.relocalizing) = frame.camera.trackingState {
            finish(reason: "tracking_relocalization", process: false); return
        }
        let reason: String?
        if !trackingNormal { reason = "tracking_limited" }
        else if frameInFlight { reason = "writer_busy" }
        else if frame.timestamp - lastTime < GaussianCapture.interval { reason = "interval" }
        else if !GaussianCapture.needsView(frame.camera.transform, after: lastPose) { reason = "similar_view" }
        else { reason = nil }
        if let reason {
            let timestamp = frame.timestamp
            worker.async {
                do { try self.store?.decision(reason, timestamp: timestamp) }
                catch { self.fail(error) }
            }
            if !trackingNormal { setStatus("Move more slowly and aim at a well-lit, textured surface.") }
            return
        }
        guard os_proc_available_memory() >= 256 * 1024 * 1024 else {
            finish(reason: "capture_memory_reserve", process: false); return
        }
        frameInFlight = true; lastTime = frame.timestamp; lastPose = frame.camera.transform
        worker.async {
            do {
                guard let store = self.store, let seed = self.seed else { return }
                let volume = try store.directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                guard (volume.volumeAvailableCapacityForImportantUsage ?? 0) > 512 * 1024 * 1024 else {
                    throw GaussianError.message(LanguageManager.string("Storage is nearly full. The captured images have been saved."))
                }
                try autoreleasepool { try GaussianCapture.write(frame, store: store, context: self.context, cloud: seed) }
                let coverage = self.coverageTracker.recordPhoto(from: frame)
                let snapshot = store.project
                DispatchQueue.main.async {
                    self.frameInFlight = false; self.current = snapshot
                    self.coverageSnapshot = coverage
                    if !self.meshAnchors.isEmpty {
                        self.meshCoveredRatio = PhotoCoverageTracker.computeMeshCoverageRatios(
                            anchors: Array(self.meshAnchors.values),
                            snapshot: coverage
                        ).covered
                    }
                    if self.isRecording { self.setStatus("Move slowly around your subject. Tap Finish when you have covered it.") }
                }
            } catch {
                do {
                    self.store?.project.lastIssue = error.localizedDescription
                    try self.store?.event("capture_frame_failed", ["arTimestamp": "\(frame.timestamp)", "error": error.localizedDescription])
                    try self.store?.save()
                } catch { self.fail(error); return }
                DispatchQueue.main.async {
                    self.frameInFlight = false; self.finish(reason: "capture_error", process: false)
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func finish(reason: String = "user_finished", process: Bool = true) {
        guard isRecording || (!isBusy && current?.phase == .capturing) else { return }
        if process && (current?.frames.count ?? 0) < 12 {
            setStatus("Capture a few more views before finishing. Move around the subject.")
            return
        }
        TorchService.shared.turnOff()
        isRecording = false; isBusy = true; processingActive = process; cameraReady = false; session.pause()
        meshAnchors.removeAll()
        meshChunkVersions.removeAll()
        meshReconstructionActive = false
        meshVersion += 1
        coverageTracker.reset()
        coverageSnapshot = .empty
        meshCoveredRatio = 0
        LocationService.shared.stopUpdating()
        setStatus("Saving your capture…")
        stop.reset()
        if !process { stop.set(reason) }
        let finalLocation = LocationService.shared.currentLocation
        worker.async {
            do {
                guard let store = self.store else {
                    DispatchQueue.main.async {
                        self.isBusy = false
                        self.processingActive = false
                    }
                    return
                }
                store.project.phase = .captured
                if store.project.location == nil { store.project.location = finalLocation }
                if reason != "user_finished" { store.project.lastIssue = reason }
                try store.event("capture_finished", ["reason": reason, "savedViews": "\(store.project.frames.count)"])
                try store.saveDataset()
                if let seed = self.seed { pc_destroy(seed); self.seed = nil }
                self.publish(store.project)
                if process { try self.process(store) }
                else { self.finished(store.project) }
            } catch { self.fail(error) }
        }
    }

    func resume() {
        guard !isBusy, !isRecording, let project = current, project.phase != .completed else { return }
        isBusy = true; processingActive = true; stop.reset(); UIApplication.shared.isIdleTimerDisabled = true
        worker.async {
            do {
                guard let store = self.store else {
                    DispatchQueue.main.async {
                        self.isBusy = false
                        self.processingActive = false
                    }
                    return
                }
                try self.process(store)
            } catch { self.fail(error) }
        }
    }
    private func process(_ store: GaussianStore) throws {
        DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = true }
        try GaussianProcessor.run(store: store, stop: stop) { self.publish($0) }
        finished(store.project)
    }
    func pause() {
        stop.set("user_paused")
        setStatus("Saving progress…")
    }
    func newCapture() {
        guard !isBusy, !isRecording else { return }
        current = nil; trackingNormal = false; cameraReady = false
        meshAnchors.removeAll()
        meshChunkVersions.removeAll()
        meshReconstructionActive = false
        meshVersion += 1
        coverageTracker.reset()
        coverageSnapshot = .empty
        meshCoveredRatio = 0
        worker.async { self.store = nil }
        setStatus("Move slowly around your subject.")
        prepare()
    }
    func leaveMode() {
        guard !isBusy, !isRecording else { return }
        TorchService.shared.turnOff()
        session.pause(); cameraReady = false; trackingNormal = false; foreground = false
        meshAnchors.removeAll()
        meshChunkVersions.removeAll()
        meshReconstructionActive = false
        meshVersion += 1
        coverageTracker.reset()
        coverageSnapshot = .empty
        meshCoveredRatio = 0
    }
    func enterMode() {
        foreground = true
        if current == nil { prepare() }
        refreshArchive()
    }
    func sceneChanged(_ phase: ScenePhase) {
        if phase != .active {
            foreground = false
            if isRecording { beginBackgroundTask(); finish(reason: "app_inactive", process: false) }
            else if isBusy { beginBackgroundTask(); stop.set("app_inactive") }
            session.pause(); cameraReady = false
        } else { foreground = true; prepare() }
    }
    func sessionWasInterrupted(_ session: ARSession) {
        if isRecording { finish(reason: "camera_interrupted", process: false) }
    }
    func session(_ session: ARSession, didFailWithError error: Error) {
        worker.async {
            do {
                self.store?.project.lastIssue = error.localizedDescription
                try self.store?.event("camera_error", ["error": error.localizedDescription]); try self.store?.save()
            } catch { self.fail(error) }
        }
        if isRecording { finish(reason: "camera_failed", process: false) }
        errorMessage = error.localizedDescription
    }
    func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool { false }

    func meshAnchorEntries() -> [(id: UUID, anchor: ARMeshAnchor, version: Int)] {
        meshAnchors.map { (id: $0.key, anchor: $0.value, version: meshChunkVersions[$0.key] ?? 0) }
    }

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        guard isRecording, !isBusy else { return }
        var addedMesh = false
        for anchor in anchors {
            if let mesh = anchor as? ARMeshAnchor {
                meshAnchors[mesh.identifier] = mesh
                meshChunkVersions[mesh.identifier, default: 0] += 1
                addedMesh = true
            }
        }
        if addedMesh {
            meshVersion += 1
            if coverageSnapshot.stats.photoCount > 0 {
                meshCoveredRatio = PhotoCoverageTracker.computeMeshCoverageRatios(
                    anchors: Array(meshAnchors.values),
                    snapshot: coverageSnapshot
                ).covered
            }
        }
    }

    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        guard isRecording, !isBusy else { return }
        var updatedMesh = false
        for anchor in anchors {
            if let mesh = anchor as? ARMeshAnchor {
                meshAnchors[mesh.identifier] = mesh
                meshChunkVersions[mesh.identifier, default: 0] += 1
                updatedMesh = true
            }
        }
        if updatedMesh {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastMeshPublishTime >= 0.4 {
                lastMeshPublishTime = now
                meshVersion += 1
                if coverageSnapshot.stats.photoCount > 0 {
                    meshCoveredRatio = PhotoCoverageTracker.computeMeshCoverageRatios(
                        anchors: Array(meshAnchors.values),
                        snapshot: coverageSnapshot
                    ).covered
                }
            }
        }
    }

    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        guard isRecording, !isBusy else { return }
        var removedMesh = false
        for anchor in anchors {
            if let mesh = anchor as? ARMeshAnchor {
                meshAnchors.removeValue(forKey: mesh.identifier)
                meshChunkVersions.removeValue(forKey: mesh.identifier)
                removedMesh = true
            }
        }
        if removedMesh {
            meshVersion += 1
            if coverageSnapshot.stats.photoCount > 0 {
                meshCoveredRatio = PhotoCoverageTracker.computeMeshCoverageRatios(
                    anchors: Array(meshAnchors.values),
                    snapshot: coverageSnapshot
                ).covered
            }
        }
    }

    func refreshArchive() {
        worker.async {
            do { let scans = try GaussianStore.list(); DispatchQueue.main.async { self.archive = scans } }
            catch { DispatchQueue.main.async { self.errorMessage = error.localizedDescription } }
        }
    }

    func importProject(from url: URL) async throws -> GaussianProject {
        let p = try await Task.detached(priority: .userInitiated) {
            try GaussianStore.importProject(from: url)
        }.value
        refreshArchive()
        return p
    }
    func open(_ project: GaussianProject) {
        guard !isBusy, !isRecording else { return }
        isBusy = true; setStatus("Opening saved scan…"); session.pause(); cameraReady = false
        worker.async {
            do {
                self.store = try GaussianStore(project: project, opening: true)
                if let store = self.store { self.finished(store.project) }
            } catch { self.fail(error) }
        }
    }
    func delete(_ project: GaussianProject) {
        guard !isBusy, !isRecording else { return }
        isBusy = true; setStatus("Deleting scan…")
        worker.async {
            do {
                if self.store?.project.id == project.id { self.store = nil }
                try FileManager.default.removeItem(at: project.directory)
                let scans = try GaussianStore.list()
                DispatchQueue.main.async {
                    self.archive = scans; self.isBusy = false
                    if self.current?.id == project.id { self.newCapture() }
                }
            } catch { self.fail(error) }
        }
    }
    func updateAnnotations(for project: GaussianProject, annotations: [CloudAnnotation]) {
        worker.async {
            do {
                let updated: GaussianProject
                if let store = self.store, store.project.id == project.id {
                    store.project.annotations = annotations.isEmpty ? nil : annotations
                    try store.event("annotations_updated", ["count": "\(annotations.count)"])
                    try store.save()
                    if annotations.isEmpty {
                        try? FileManager.default.removeItem(at: store.project.annotationsGeoJSONURL)
                    } else {
                        try AnnotationExporter.geoJSONData(
                            for: annotations,
                            exportMetadata: AnnotationExportMetadata(gaussian: store.project)
                        )
                        .write(to: store.project.annotationsGeoJSONURL, options: .atomic)
                    }
                    updated = store.project
                } else {
                    updated = try GaussianStore.updateAnnotations(for: project, annotations: annotations)
                }
                let scans = (try? GaussianStore.list()) ?? []
                DispatchQueue.main.async {
                    if self.current?.id == updated.id {
                        self.current = updated
                    }
                    self.archive = scans
                }
            } catch {
                DispatchQueue.main.async {
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func updateProjectOrganization(
        for project: GaussianProject,
        title: String?,
        projectDescription: String?,
        tags: [String],
        collectionIDs: [UUID]
    ) {
        worker.async {
            do {
                let updated: GaussianProject
                if let store = self.store, store.project.id == project.id {
                    let defaultTitle = store.project.startedAt.formatted(date: .abbreviated, time: .shortened)
                    let trimmedTitle = ProjectTagCatalog.trimmedOrNil(title)
                    store.project.customTitle = (trimmedTitle == defaultTitle) ? nil : trimmedTitle
                    store.project.projectDescription = ProjectTagCatalog.trimmedOrNil(projectDescription)
                    store.project.tags = ProjectTagCatalog.normalizedOrNil(tags)
                    var seen = Set<UUID>()
                    let dedupedIDs = collectionIDs.filter { seen.insert($0).inserted }
                    store.project.collectionIDs = dedupedIDs.isEmpty ? nil : dedupedIDs
                    try store.event("project_organization_updated", [
                        "tags": "\(store.project.tags?.count ?? 0)",
                        "collections": "\(store.project.collectionIDs?.count ?? 0)"
                    ])
                    try store.save()
                    updated = store.project
                } else {
                    updated = try GaussianStore.updateProjectOrganization(
                        for: project,
                        title: title,
                        projectDescription: projectDescription,
                        tags: tags,
                        collectionIDs: collectionIDs
                    )
                }
                let scans = (try? GaussianStore.list()) ?? []
                DispatchQueue.main.async {
                    if self.current?.id == updated.id {
                        self.current = updated
                    }
                    self.archive = scans
                }
            } catch {
                DispatchQueue.main.async {
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    enum ShareKind: Equatable { case scene, images, capture, report(ReportFormat), log }
    func share(_ kind: ShareKind) {
        guard !isBusy, !isRecording, current != nil else { return }
        let isReport: Bool
        if case .report = kind { isReport = true } else { isReport = false }
        isBusy = true; setStatus(isReport ? "Writing your report…" : "Preparing export…")
        worker.async {
            do {
                guard let store = self.store else {
                    DispatchQueue.main.async { self.isBusy = false }
                    return
                }
                try store.event("export_requested", ["kind": "\(kind)"])
                try store.save()
                let urls: [URL]
                switch kind {
                case .scene:
                    guard store.project.hasResult else { throw GaussianError.message(LanguageManager.string("The 3D scene is not ready yet.")) }
                    var sceneURLs = [store.project.resultURL, store.directory.appendingPathComponent("scan.json")]
                    if FileManager.default.fileExists(atPath: store.project.annotationsGeoJSONURL.path) {
                        sceneURLs.append(store.project.annotationsGeoJSONURL)
                    }
                    urls = sceneURLs
                case .images: urls = [try store.exportImages()]
                case .capture: urls = [try store.exportInputs()]
                case .log: urls = [store.directory.appendingPathComponent("scan.json"), store.directory.appendingPathComponent("events.jsonl")]
                case .report(let format): urls = [try ScanReport.gaussian(store.project, format: format)]
                }
                try store.event("export_prepared", ["kind": "\(kind)", "files": urls.map(\.lastPathComponent).joined(separator: ", ")])
                try store.save()
                let snapshot = store.project
                DispatchQueue.main.async { self.current = snapshot; self.isBusy = false; self.statusFromProject = true; self.status = snapshot.phase.title; self.sharing = SharedFiles(urls: urls) }
            } catch { self.fail(error) }
        }
    }

    func exportImages(for project: GaussianProject, completion: @escaping (URL) -> Void) {
        worker.async {
            do {
                let url = try GaussianStore.exportImages(for: project)
                DispatchQueue.main.async { completion(url) }
            } catch {
                DispatchQueue.main.async { self.errorMessage = error.localizedDescription }
            }
        }
    }
    private func publish(_ project: GaussianProject) {
        DispatchQueue.main.async { self.current = project; self.statusFromProject = true; self.status = project.phase.title }
    }
    private func finished(_ project: GaussianProject) {
        ReportPreviewRenderer.writeGaussianThumbnail(for: project)
        let scans = (try? GaussianStore.list()) ?? []
        DispatchQueue.main.async {
            self.current = project; self.archive = scans; self.isBusy = false; self.processingActive = false
            self.statusFromProject = true
            self.status = [.paused, .captured].contains(project.phase) ? (project.issueDescription ?? project.phase.title) : project.phase.title
            UIApplication.shared.isIdleTimerDisabled = false
            self.endBackgroundTask()
        }
    }
    private func fail(_ error: Error) {
        // Call on the worker. Do not convert a share/report failure into a failed reconstruction.
        if let store, [.capturing, .preparing, .training].contains(store.project.phase) {
            store.project.phase = .failed; store.project.lastIssue = error.localizedDescription
            do { try store.event("failure", ["error": error.localizedDescription]); try store.save() }
            catch { DispatchQueue.main.async { self.setStatus("The scan log could not be saved. Check available storage.") } }
        }
        let snapshot = store?.project
        DispatchQueue.main.async {
            self.current = snapshot; self.isBusy = false; self.isRecording = false; self.processingActive = false
            if let snapshot {
                self.statusFromProject = true
                self.status = snapshot.phase.title
            } else {
                self.setStatus("Move slowly around your subject.")
            }
            self.errorMessage = snapshot?.phase == .failed
                ? LanguageManager.string("Could not complete processing. Your saved capture is available in the archive. See Details for the recorded error.")
                : error.localizedDescription
            UIApplication.shared.isIdleTimerDisabled = false; self.endBackgroundTask()
        }
    }
    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Save Gaussian progress") { [weak self] in
            self?.stop.set("background_time_expired"); self?.endBackgroundTask()
        }
    }
    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask); backgroundTask = .invalid
    }
    private static func deviceIdentifier() -> String {
        var size = 0; sysctlbyname("hw.machine", nil, &size, nil, 0)
        var bytes = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.machine", &bytes, &size, nil, 0)
        return size > 0 ? String(cString: bytes) : UIDevice.current.model
    }
}
