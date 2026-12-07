import Foundation

enum PhotogrammetryCaptureMode: String, Codable, CaseIterable, Identifiable {
    case object
    case area

    var id: String { rawValue }

    var title: String {
        switch self {
        case .object: return LanguageManager.string("Object")
        case .area: return LanguageManager.string("Area")
        }
    }

    var subtitle: String {
        switch self {
        case .object: return LanguageManager.string("Object with bounding box & multi-pass")
        case .area: return LanguageManager.string("Open area or wall without bounding box")
        }
    }
}

enum PhotogrammetryPhase: String, Codable {
    case ready
    case detecting
    case capturing
    case captured
    case reconstructing
    case completed
    case failed
    case cancelled

    var title: String {
        switch self {
        case .ready: return LanguageManager.string("Ready to capture")
        case .detecting: return LanguageManager.string("Detecting object…")
        case .capturing: return LanguageManager.string("Capturing photos…")
        case .captured: return LanguageManager.string("Photos saved")
        case .reconstructing: return LanguageManager.string("Building 3D model…")
        case .completed: return LanguageManager.string("3D model ready")
        case .failed: return LanguageManager.string("Processing needs attention")
        case .cancelled: return LanguageManager.string("Capture cancelled")
        }
    }
}

struct PhotogrammetryProject: Codable, Identifiable, Equatable {
    var schemaVersion: Int = 1
    let id: UUID
    let startedAt: Date
    var updatedAt: Date
    let appVersion: String
    let appBuild: String
    let device: String
    let operatingSystem: String
    var captureMode: PhotogrammetryCaptureMode
    var phase: PhotogrammetryPhase = .ready
    var shotCount: Int = 0
    var passCount: Int = 1
    var processingSeconds: Double = 0
    var lastIssue: String?
    var location: GeoLocation?
    var customTitle: String? = nil
    var projectDescription: String? = nil
    var tags: [String]? = nil
    var collectionIDs: [UUID]? = nil

    static let supportedImageExtensions: Set<String> = ["heic", "heif", "jpg", "jpeg", "png"]

    func directory(in baseRoot: URL? = nil) -> URL {
        (baseRoot ?? PhotogrammetryStore.root).appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func imagesDirectory(in baseRoot: URL? = nil) -> URL {
        directory(in: baseRoot).appendingPathComponent("images", isDirectory: true)
    }

    func checkpointsDirectory(in baseRoot: URL? = nil) -> URL {
        directory(in: baseRoot).appendingPathComponent("checkpoints", isDirectory: true)
    }

    func modelURL(in baseRoot: URL? = nil) -> URL {
        directory(in: baseRoot).appendingPathComponent("model.usdz")
    }

    func metadataURL(in baseRoot: URL? = nil) -> URL {
        directory(in: baseRoot).appendingPathComponent("scan.json")
    }

    func previewImageURL(in baseRoot: URL? = nil) -> URL {
        directory(in: baseRoot).appendingPathComponent("preview.png")
    }

    func imageURLs(in baseRoot: URL? = nil) -> [URL] {
        let dir = imagesDirectory(in: baseRoot)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return urls
            .filter { Self.supportedImageExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    var directory: URL { directory(in: nil) }
    var imagesDirectory: URL { imagesDirectory(in: nil) }
    var checkpointsDirectory: URL { checkpointsDirectory(in: nil) }
    var modelURL: URL { modelURL(in: nil) }
    var metadataURL: URL { metadataURL(in: nil) }
    var previewImageURL: URL { previewImageURL(in: nil) }
    var imageURLs: [URL] { imageURLs(in: nil) }

    var hasImages: Bool { !imageURLs.isEmpty }
    var displayShotCount: Int { max(shotCount, imageURLs.count) }
    var hasModel: Bool { FileManager.default.fileExists(atPath: modelURL.path) }
    var hasPreviewImage: Bool { FileManager.default.fileExists(atPath: previewImageURL.path) }

    var title: String {
        if let custom = ProjectTagCatalog.trimmedOrNil(customTitle) {
            return custom
        }
        return startedAt.formatted(date: .abbreviated, time: .shortened)
    }
}

enum PhotogrammetryError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text):
            return text
        }
    }
}
