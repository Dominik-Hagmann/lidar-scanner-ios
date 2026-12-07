import AVFoundation
import Combine
import Foundation
import RealityKit
import SwiftUI

@MainActor
final class PhotogrammetryModel: ObservableObject {
    @Published var captureMode: PhotogrammetryCaptureMode = .object {
        didSet {
            guard captureMode != oldValue, !isRecording, !isReconstructing, current == nil else { return }
            if let session = captureSession, case .ready = session.state {
                setStatus(captureMode == .object ? "Aim at the object and tap Start Detection." : "Point at the surface or area and tap Start Capture.")
            }
        }
    }
    @Published private(set) var current: PhotogrammetryProject?
    @Published private(set) var archive: [PhotogrammetryProject] = []

    @Published private(set) var sessionState: ObjectCaptureSession.CaptureState = .initializing
    @Published private(set) var feedback: Set<ObjectCaptureSession.Feedback> = []
    @Published private(set) var tracking: ObjectCaptureSession.Tracking = .notAvailable
    @Published private(set) var numberOfShotsTaken: Int = 0
    @Published private(set) var maxInputImages: Int = 200
    @Published private(set) var canRequestImageCapture: Bool = false
    @Published private(set) var userCompletedScanPass: Bool = false
    @Published private(set) var isPaused: Bool = false

    @Published private(set) var isRecording = false
    @Published private(set) var isReconstructing = false
    @Published private(set) var isBusy = false
    @Published private(set) var reconstructionProgress: Double = 0
    @Published private(set) var reconstructionStageText: String = ""
    @Published private(set) var status: String = LanguageManager.string("Point the camera at your subject or area.")
    @Published private(set) var cameraDenied = false
    @Published private(set) var startFailed = false

    @Published var showPointCloudOverlay = true
    @Published var isAutoCaptureEnabled = true {
        didSet {
            captureSession?.isAutoCaptureEnabled = isAutoCaptureEnabled
        }
    }
    @Published var errorMessage: String?
    @Published var sharing: SharedFiles?

    @Published private(set) var captureSession: ObjectCaptureSession?

    let isSupported: Bool = ObjectCaptureSession.isSupported && PhotogrammetrySession.isSupported

    private var photogrammetrySession: PhotogrammetrySession?
    private var observerTasks: [Task<Void, Never>] = []
    private var startTask: Task<Void, Never>?
    private var reconstructionTask: Task<Void, Never>?
    private var activeCaptureProject: PhotogrammetryProject?
    private var foreground = true
    private var statusPhrase = L10nPhrase("Point the camera at your subject or area.")
    private var statusFromProject = false
    private var stagePhrase: L10nPhrase?
    private var cancellables: Set<AnyCancellable> = []

    init() {
        LanguageManager.shared.$selection
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshLocalizedText()
            }
            .store(in: &cancellables)
        refreshArchive()
    }

    deinit {
        startTask?.cancel()
        observerTasks.forEach { $0.cancel() }
        reconstructionTask?.cancel()
        photogrammetrySession?.cancel()
    }

    private func setStatus(_ key: String, _ args: String...) {
        statusFromProject = false
        statusPhrase = L10nPhrase(key, args)
        status = statusPhrase.localized
    }

    private func refreshLocalizedText() {
        if statusFromProject, let project = current {
            status = project.phase.title
        } else {
            status = statusPhrase.localized
        }
        if let stagePhrase {
            reconstructionStageText = stagePhrase.localized
        }
        objectWillChange.send()
    }

    var feedbackBannerText: String? {
        if feedback.contains(.environmentTooDark) {
            return LanguageManager.string("Environment is too dark. Turn on more light or the torch.")
        }
        if feedback.contains(.environmentLowLight) {
            return LanguageManager.string("Low light detected. Additional illumination helps.")
        }
        if feedback.contains(.movingTooFast) {
            return LanguageManager.string("Moving too fast. Move the camera more slowly.")
        }
        if feedback.contains(.outOfFieldOfView) {
            return LanguageManager.string("Keep the subject within the camera frame.")
        }
        if feedback.contains(.objectTooClose) {
            return LanguageManager.string("Too close. Step slightly back.")
        }
        if feedback.contains(.objectTooFar) {
            return LanguageManager.string("Too far away. Move slightly closer.")
        }
        if feedback.contains(.objectNotDetected) {
            return LanguageManager.string("Object not yet detected. Aim directly at the subject.")
        }
        if feedback.contains(.objectNotFlippable) {
            return LanguageManager.string("This object may not need flipping; tap Finish if covered.")
        }
        if feedback.contains(.overCapturing) {
            return LanguageManager.string("Plenty of photos from this angle. Move to an uncovered side.")
        }
        return nil
    }

    var trackingNormal: Bool {
        if case .normal = tracking { return true }
        return false
    }

    func enterMode() {
        foreground = true
        refreshArchive()
        if current == nil && captureSession == nil && !isReconstructing {
            prepare()
        }
    }

    func leaveMode() {
        foreground = false
        TorchService.shared.turnOff()
        if !isRecording && !isReconstructing && !isBusy {
            teardownCaptureSession(discardIfEmpty: true)
        }
    }

    func sceneChanged(_ phase: ScenePhase) {
        if phase != .active {
            foreground = false
            TorchService.shared.turnOff()
            if !isReconstructing {
                if isRecording {
                    captureSession?.pause()
                } else {
                    teardownCaptureSession(discardIfEmpty: true)
                }
            }
        } else {
            foreground = true
            if isRecording {
                captureSession?.resume()
            } else if current == nil && captureSession == nil && !isReconstructing {
                prepare()
            }
        }
    }

    func prepare() {
        guard foreground, current == nil, captureSession == nil, startTask == nil, !isReconstructing else { return }
        startFailed = false
        guard isSupported else {
            setStatus("Apple Photogrammetry requires an iPhone or iPad with LiDAR and iOS 17 or later. The Simulator cannot capture photos.")
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            scheduleLiveCaptureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] allowed in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if allowed {
                        self.scheduleLiveCaptureSession()
                    } else {
                        self.cameraDenied = true
                        self.setStatus("Please allow camera access in the device settings.")
                    }
                }
            }
        default:
            cameraDenied = true
            setStatus("Please allow camera access in the device settings.")
        }
    }

    func retryCamera() {
        startFailed = false
        errorMessage = nil
        prepare()
    }

    private func scheduleLiveCaptureSession() {
        guard foreground, isSupported, current == nil, captureSession == nil else { return }
        startTask?.cancel()
        setStatus("Preparing camera…")
        startTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self, !Task.isCancelled, self.foreground, self.current == nil else { return }
            self.startTask = nil
            self.startLiveCaptureSessionNow()
        }
    }

    private func startLiveCaptureSessionNow() {
        guard foreground, isSupported, current == nil else { return }
        teardownCaptureSession(discardIfEmpty: true)

        let now = Date()
        var project = PhotogrammetryProject(
            id: UUID(),
            startedAt: now,
            updatedAt: now,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            device: Self.deviceIdentifier(),
            operatingSystem: UIDevice.current.systemVersion,
            captureMode: captureMode,
            phase: .ready
        )
        LocationService.shared.startUpdating()
        project.location = LocationService.shared.currentLocation

        do {
            try PhotogrammetryStore.createDirectories(for: project)
        } catch {
            startFailed = true
            errorMessage = error.localizedDescription
            setStatus("Camera could not start. Tap Retry to try again.")
            return
        }

        activeCaptureProject = project
        let session = ObjectCaptureSession()
        var config = ObjectCaptureSession.Configuration()
        config.checkpointDirectory = project.checkpointsDirectory
        config.isOverCaptureEnabled = true

        cameraDenied = false
        startFailed = false
        captureSession = session
        sessionState = session.state
        numberOfShotsTaken = 0
        userCompletedScanPass = false
        canRequestImageCapture = false
        isPaused = false
        feedback = []
        tracking = session.cameraTracking
        setStatus("Preparing camera…")

        attachObservers(to: session)
        session.start(imagesDirectory: project.imagesDirectory, configuration: config)
        session.isAutoCaptureEnabled = isAutoCaptureEnabled
        session.shouldPlayHaptics = true
        maxInputImages = session.maximumNumberOfInputImages
        handleCaptureStateChange(session.state)
    }

    private func attachObservers(to session: ObjectCaptureSession) {
        observerTasks.forEach { $0.cancel() }
        observerTasks.removeAll()

        observerTasks.append(Task { [weak self] in
            for await state in session.stateUpdates {
                guard let self, !Task.isCancelled else { break }
                self.handleCaptureStateChange(state)
            }
        })

        observerTasks.append(Task { [weak self] in
            for await newFeedback in session.feedbackUpdates {
                guard let self, !Task.isCancelled else { break }
                self.feedback = newFeedback
            }
        })

        observerTasks.append(Task { [weak self] in
            for await newTracking in session.cameraTrackingUpdates {
                guard let self, !Task.isCancelled else { break }
                self.tracking = newTracking
            }
        })

        observerTasks.append(Task { [weak self] in
            for await count in session.numberOfShotsTakenUpdates {
                guard let self, !Task.isCancelled else { break }
                self.numberOfShotsTaken = count
                if var active = self.activeCaptureProject {
                    active.shotCount = max(active.shotCount, count)
                    self.activeCaptureProject = active
                }
            }
        })

        observerTasks.append(Task { [weak self] in
            for await completed in session.userCompletedScanPassUpdates {
                guard let self, !Task.isCancelled else { break }
                self.userCompletedScanPass = completed
            }
        })

        observerTasks.append(Task { [weak self] in
            for await canShoot in session.canRequestImageCaptureUpdates {
                guard let self, !Task.isCancelled else { break }
                self.canRequestImageCapture = canShoot
            }
        })

        observerTasks.append(Task { [weak self] in
            for await paused in session.isPausedUpdates {
                guard let self, !Task.isCancelled else { break }
                self.isPaused = paused
            }
        })
    }

    private func handleCaptureStateChange(_ state: ObjectCaptureSession.CaptureState) {
        sessionState = state
        switch state {
        case .initializing:
            isRecording = false
            setStatus("Preparing camera…")
        case .ready:
            isRecording = false
            setStatus(captureMode == .object ? "Aim at the object and tap Start Detection." : "Point at the surface or area and tap Start Capture.")
        case .detecting:
            isRecording = true
            activeCaptureProject?.captureMode = captureMode
            activeCaptureProject?.phase = .detecting
            setStatus("Adjust the bounding box, then tap Start Capture.")
        case .capturing:
            isRecording = true
            activeCaptureProject?.captureMode = captureMode
            activeCaptureProject?.phase = .capturing
            setStatus("Move steadily around your subject. All photos are saved automatically.")
        case .finishing:
            isRecording = true
            setStatus("Finalizing captured photos…")
        case .completed:
            isRecording = false
            completeCaptureSession()
        case .failed(let error):
            isRecording = false
            handleCaptureFailure(error)
        }
    }

    func beginCaptureFlow() {
        guard let session = captureSession else { return }
        let liveState = session.state
        activeCaptureProject?.captureMode = captureMode
        switch (captureMode, liveState) {
        case (.object, .ready):
            let started = session.startDetecting()
            if !started {
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                setStatus("Point directly at a well-lit object on a textured surface, then tap Start Detection again.")
            }
        case (.object, .detecting):
            session.startCapturing()
        case (.area, .ready):
            session.startCapturing()
        default:
            break
        }
    }

    func resetDetection() {
        _ = captureSession?.resetDetection()
    }

    func requestManualShot() {
        guard let session = captureSession, session.canRequestImageCapture else { return }
        session.requestImageCapture()
    }

    func beginAdditionalPass(afterFlip: Bool) {
        guard let session = captureSession else { return }
        if afterFlip {
            session.beginNewScanPassAfterFlip()
        } else {
            session.beginNewScanPass()
        }
        activeCaptureProject?.passCount += 1
    }

    func finishCapture() {
        captureSession?.finish()
    }

    func cancelCapture() {
        guard let session = captureSession else { return }
        session.cancel()
        TorchService.shared.turnOff()
        LocationService.shared.stopUpdating()
        isRecording = false

        observerTasks.forEach { $0.cancel() }
        observerTasks.removeAll()
        captureSession = nil

        if var project = activeCaptureProject {
            activeCaptureProject = nil
            let diskImages = project.imageURLs
            if diskImages.isEmpty {
                try? PhotogrammetryStore.delete(project)
                scheduleLiveCaptureSession()
            } else {
                project.shotCount = diskImages.count
                project.phase = .captured
                project.lastIssue = "user_cancelled"
                if project.location == nil {
                    project.location = LocationService.shared.currentLocation
                }
                try? PhotogrammetryStore.save(project)
                PhotogrammetryStore.writeThumbnail(for: project)
                current = project
                refreshArchive()
                setStatus("Capture stopped. All %@ captured photos were saved.", "\(diskImages.count)")
            }
        } else {
            scheduleLiveCaptureSession()
        }
    }

    private func completeCaptureSession() {
        TorchService.shared.turnOff()
        let finalLocation = LocationService.shared.currentLocation
        LocationService.shared.stopUpdating()

        observerTasks.forEach { $0.cancel() }
        observerTasks.removeAll()
        // Release ObjectCaptureSession before creating PhotogrammetrySession.
        captureSession = nil

        guard var project = activeCaptureProject else {
            prepare()
            return
        }
        activeCaptureProject = nil

        let savedImages = project.imageURLs
        project.shotCount = savedImages.count
        project.phase = .captured
        if project.location == nil {
            project.location = finalLocation
        }

        guard !savedImages.isEmpty else {
            try? PhotogrammetryStore.delete(project)
            setStatus("No photos were saved. Please try again.")
            scheduleLiveCaptureSession()
            return
        }

        do {
            try PhotogrammetryStore.save(project)
            PhotogrammetryStore.writeThumbnail(for: project)
        } catch {
            errorMessage = error.localizedDescription
        }

        current = project
        refreshArchive()

        if savedImages.count >= 3 {
            reconstruct(project)
        } else {
            setStatus("Saved %@ photos. At least 3 photos are needed for on-device 3D reconstruction.", "\(savedImages.count)")
        }
    }

    private func handleCaptureFailure(_ error: Error) {
        TorchService.shared.turnOff()
        let finalLocation = LocationService.shared.currentLocation
        LocationService.shared.stopUpdating()

        observerTasks.forEach { $0.cancel() }
        observerTasks.removeAll()
        captureSession = nil

        if var project = activeCaptureProject {
            activeCaptureProject = nil
            let savedImages = project.imageURLs
            if savedImages.isEmpty {
                try? PhotogrammetryStore.delete(project)
                startFailed = true
                errorMessage = error.localizedDescription
                setStatus("Camera could not start. Tap Retry to try again.")
            } else {
                project.shotCount = savedImages.count
                project.phase = .captured
                project.lastIssue = error.localizedDescription
                if project.location == nil {
                    project.location = finalLocation
                }
                try? PhotogrammetryStore.save(project)
                PhotogrammetryStore.writeThumbnail(for: project)
                current = project
                refreshArchive()
                errorMessage = error.localizedDescription
                setStatus("Capture interrupted, but %@ photos were saved.", "\(savedImages.count)")
            }
        } else {
            errorMessage = error.localizedDescription
        }
    }

    func reconstruct(_ project: PhotogrammetryProject) {
        guard !isReconstructing, !isRecording else { return }
        guard PhotogrammetrySession.isSupported else {
            errorMessage = LanguageManager.string("Apple Photogrammetry is not supported on this device.")
            return
        }
        guard project.displayShotCount >= 3 else {
            errorMessage = LanguageManager.string("At least 3 photos are needed for on-device 3D reconstruction.")
            return
        }

        var working = project
        working.phase = .reconstructing
        working.lastIssue = nil
        try? PhotogrammetryStore.save(working)
        current = working

        isReconstructing = true
        isBusy = true
        reconstructionProgress = 0
        stagePhrase = L10nPhrase("Preparing photos…")
        reconstructionStageText = stagePhrase?.localized ?? ""
        statusFromProject = true
        status = working.phase.title
        UIApplication.shared.isIdleTimerDisabled = true

        let startUptime = ProcessInfo.processInfo.systemUptime
        reconstructionTask?.cancel()
        reconstructionTask = Task { [weak self] in
            guard let self else { return }
            do {
                var config = PhotogrammetrySession.Configuration()
                if FileManager.default.fileExists(atPath: working.checkpointsDirectory.path) {
                    config.checkpointDirectory = working.checkpointsDirectory
                }
                config.isObjectMaskingEnabled = (working.captureMode == .object)
                config.ignoreBoundingBox = (working.captureMode == .area)
                config.sampleOrdering = .sequential
                config.featureSensitivity = .normal

                let session = try PhotogrammetrySession(input: working.imagesDirectory, configuration: config)
                self.photogrammetrySession = session

                if FileManager.default.fileExists(atPath: working.modelURL.path) {
                    try? FileManager.default.removeItem(at: working.modelURL)
                }

                let request = PhotogrammetrySession.Request.modelFile(url: working.modelURL, detail: .reduced)
                try session.process(requests: [request])

                var modelCompleted = false
                outputLoop: for try await output in session.outputs {
                    if Task.isCancelled { break outputLoop }
                    switch output {
                    case .requestProgress(_, let fractionComplete):
                        self.reconstructionProgress = min(1, max(0, fractionComplete))
                    case .requestProgressInfo(_, let info):
                        if let stage = info.processingStage {
                            let key = Self.stageTitleKey(for: stage)
                            self.stagePhrase = L10nPhrase(key)
                            self.reconstructionStageText = self.stagePhrase?.localized ?? ""
                        }
                    case .requestComplete(_, let result):
                        if case .modelFile = result {
                            modelCompleted = true
                            self.reconstructionProgress = 1.0
                        }
                    case .requestError(_, let err):
                        throw err
                    case .processingCancelled:
                        working.phase = .captured
                        working.processingSeconds += ProcessInfo.processInfo.systemUptime - startUptime
                        try? PhotogrammetryStore.save(working)
                        self.finishReconstruction(project: working, error: nil)
                        return
                    case .processingComplete:
                        break outputLoop
                    default:
                        break
                    }
                }

                if modelCompleted || working.hasModel {
                    working.phase = .completed
                    working.processingSeconds += ProcessInfo.processInfo.systemUptime - startUptime
                    try? PhotogrammetryStore.save(working)
                    PhotogrammetryStore.cleanupCheckpoints(for: working)
                    PhotogrammetryStore.writeThumbnail(for: working)
                    self.finishReconstruction(project: working, error: nil)
                } else {
                    working.phase = .captured
                    working.processingSeconds += ProcessInfo.processInfo.systemUptime - startUptime
                    try? PhotogrammetryStore.save(working)
                    self.finishReconstruction(project: working, error: nil)
                }
            } catch is CancellationError {
                working.phase = .captured
                working.processingSeconds += ProcessInfo.processInfo.systemUptime - startUptime
                try? PhotogrammetryStore.save(working)
                self.finishReconstruction(project: working, error: nil)
            } catch {
                working.phase = .failed
                working.lastIssue = error.localizedDescription
                working.processingSeconds += ProcessInfo.processInfo.systemUptime - startUptime
                try? PhotogrammetryStore.save(working)
                self.finishReconstruction(project: working, error: error)
            }
        }
    }

    private func finishReconstruction(project: PhotogrammetryProject, error: Error?) {
        photogrammetrySession = nil
        reconstructionTask = nil
        isReconstructing = false
        isBusy = false
        if project.phase == .completed {
            reconstructionProgress = 1.0
            reconstructionStageText = ""
            stagePhrase = nil
        }
        UIApplication.shared.isIdleTimerDisabled = false
        current = project
        statusFromProject = true
        status = project.phase.title
        refreshArchive()
        if let error {
            errorMessage = error.localizedDescription
        }
    }

    func cancelReconstruction() {
        photogrammetrySession?.cancel()
        reconstructionTask?.cancel()
    }

    func open(_ project: PhotogrammetryProject) {
        guard !isRecording, !isReconstructing, !isBusy else { return }
        teardownCaptureSession(discardIfEmpty: true)
        current = project
        statusFromProject = true
        status = project.phase.title
    }

    func newCapture() {
        guard !isRecording, !isReconstructing, !isBusy else { return }
        current = nil
        statusFromProject = false
        prepare()
    }

    func delete(_ project: PhotogrammetryProject) {
        guard !isRecording, !isReconstructing, !isBusy else { return }
        do {
            try PhotogrammetryStore.delete(project)
            refreshArchive()
            if current?.id == project.id {
                newCapture()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func refreshArchive() {
        let activeReconstructionID = isReconstructing ? current?.id : nil
        Task.detached(priority: .userInitiated) { [weak self] in
            let loaded = (try? PhotogrammetryStore.list(reconcilingStaleExcept: activeReconstructionID)) ?? []
            await MainActor.run {
                self?.archive = loaded
            }
        }
    }

    enum ShareKind {
        case model
        case images
        case capture
    }

    func share(_ kind: ShareKind) {
        guard !isRecording, !isReconstructing, !isBusy, let project = current else { return }
        isBusy = true
        setStatus("Preparing export…")
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let urls: [URL]
                switch kind {
                case .model:
                    guard project.hasModel else {
                        throw PhotogrammetryError.message(LanguageManager.string("The 3D model is not ready yet."))
                    }
                    urls = [project.modelURL, project.metadataURL].filter { FileManager.default.fileExists(atPath: $0.path) }
                case .images:
                    urls = [try PhotogrammetryStore.exportImages(for: project)]
                case .capture:
                    urls = [try PhotogrammetryStore.exportCapture(for: project)]
                }
                await MainActor.run {
                    guard let self else { return }
                    self.isBusy = false
                    self.statusFromProject = true
                    self.status = project.phase.title
                    self.sharing = SharedFiles(urls: urls)
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    self.isBusy = false
                    self.statusFromProject = true
                    self.status = project.phase.title
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func exportImages(for project: PhotogrammetryProject, completion: @escaping (URL) -> Void) {
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let url = try PhotogrammetryStore.exportImages(for: project)
                await MainActor.run {
                    completion(url)
                }
            } catch {
                await MainActor.run {
                    self?.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func teardownCaptureSession(discardIfEmpty: Bool) {
        startTask?.cancel()
        startTask = nil
        observerTasks.forEach { $0.cancel() }
        observerTasks.removeAll()
        if let session = captureSession {
            session.cancel()
            captureSession = nil
        }
        if discardIfEmpty, let project = activeCaptureProject {
            if project.imageURLs.isEmpty {
                try? PhotogrammetryStore.delete(project)
            }
            activeCaptureProject = nil
        }
        isRecording = false
    }

    private static func stageTitleKey(for stage: PhotogrammetrySession.Output.ProcessingStage) -> String {
        switch stage {
        case .preProcessing: return "Preparing photos…"
        case .imageAlignment: return "Aligning camera views…"
        case .pointCloudGeneration: return "Generating dense point cloud…"
        case .meshGeneration: return "Reconstructing 3D mesh…"
        case .textureMapping: return "Mapping surface textures…"
        case .optimization: return "Optimizing USDZ model…"
        @unknown default: return "Building 3D model…"
        }
    }

    private static func deviceIdentifier() -> String {
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        var bytes = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.machine", &bytes, &size, nil, 0)
        return size > 0 ? String(cString: bytes) : UIDevice.current.model
    }
}
