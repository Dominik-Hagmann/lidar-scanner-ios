import Foundation
import ImageIO
import UIKit

enum PhotogrammetryStore {
    static var root: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PhotogrammetryScans", isDirectory: true)
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func createDirectories(for project: PhotogrammetryProject, baseRoot: URL? = nil) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: project.directory(in: baseRoot), withIntermediateDirectories: true)
        try fm.createDirectory(at: project.imagesDirectory(in: baseRoot), withIntermediateDirectories: true)
        try fm.createDirectory(at: project.checkpointsDirectory(in: baseRoot), withIntermediateDirectories: true)
    }

    static func save(_ project: PhotogrammetryProject, baseRoot: URL? = nil) throws {
        let fm = FileManager.default
        let dir = project.directory(in: baseRoot)
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var copy = project
        copy.updatedAt = Date()
        let data = try encoder.encode(copy)
        try data.write(to: project.metadataURL(in: baseRoot), options: .atomic)
    }

    static func list(
        baseRoot: URL? = nil,
        reconcilingStaleExcept activeReconstructionID: UUID? = nil
    ) throws -> [PhotogrammetryProject] {
        let rootURL = baseRoot ?? root
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootURL.path) else { return [] }
        return try fm.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ).compactMap { directory in
            let metaURL = directory.appendingPathComponent("scan.json")
            guard let data = try? Data(contentsOf: metaURL),
                  var project = try? decoder.decode(PhotogrammetryProject.self, from: data) else {
                return nil
            }
            if project.phase == .reconstructing, project.id != activeReconstructionID {
                let modelURL = project.modelURL(in: baseRoot)
                let modelSize = (try? fm.attributesOfItem(atPath: modelURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                if fm.fileExists(atPath: modelURL.path), modelSize > 0 {
                    project.phase = .completed
                    try? save(project, baseRoot: baseRoot)
                    cleanupCheckpoints(for: project, baseRoot: baseRoot)
                    if !fm.fileExists(atPath: project.previewImageURL(in: baseRoot).path) {
                        writeThumbnail(for: project, baseRoot: baseRoot)
                    }
                } else {
                    project.phase = .captured
                    try? save(project, baseRoot: baseRoot)
                }
            }
            return project
        }.sorted { $0.startedAt > $1.startedAt }
    }

    static func delete(_ project: PhotogrammetryProject, baseRoot: URL? = nil) throws {
        let dir = project.directory(in: baseRoot)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    static func writeThumbnail(for project: PhotogrammetryProject, baseRoot: URL? = nil) {
        let images = project.imageURLs(in: baseRoot)
        guard let firstURL = images.first,
              let source = CGImageSourceCreateWithURL(firstURL as CFURL, nil) else {
            return
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 480
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return
        }
        let uiImage = UIImage(cgImage: cgImage)
        if let pngData = uiImage.pngData() {
            try? pngData.write(to: project.previewImageURL(in: baseRoot), options: .atomic)
        }
    }

    static func exportImages(for project: PhotogrammetryProject, baseRoot: URL? = nil) throws -> URL {
        let images = project.imageURLs(in: baseRoot)
        guard !images.isEmpty else {
            throw PhotogrammetryError.message(LanguageManager.string("No captured images available for export."))
        }
        return try ZipArchive.zipFiles(
            images,
            folderName: "images",
            zipFileName: "Images-\(project.id.uuidString.prefix(8)).zip"
        )
    }

    static func exportCapture(for project: PhotogrammetryProject, baseRoot: URL? = nil) throws -> URL {
        let fm = FileManager.default
        let exportRoot = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let capture = exportRoot.appendingPathComponent("Photogrammetry", isDirectory: true)
        let captureImages = capture.appendingPathComponent("images", isDirectory: true)
        try fm.createDirectory(at: captureImages, withIntermediateDirectories: true)

        let metaSource = project.metadataURL(in: baseRoot)
        if fm.fileExists(atPath: metaSource.path) {
            try fm.copyItem(at: metaSource, to: capture.appendingPathComponent("scan.json"))
        }

        let modelSource = project.modelURL(in: baseRoot)
        if fm.fileExists(atPath: modelSource.path) {
            try fm.copyItem(at: modelSource, to: capture.appendingPathComponent("model.usdz"))
        }

        let imagesDir = project.imagesDirectory(in: baseRoot)
        if fm.fileExists(atPath: imagesDir.path),
           let files = try? fm.contentsOfDirectory(
               at: imagesDir,
               includingPropertiesForKeys: nil,
               options: [.skipsHiddenFiles]
           ) {
            for file in files {
                let dest = captureImages.appendingPathComponent(file.lastPathComponent)
                if !fm.fileExists(atPath: dest.path) {
                    try fm.copyItem(at: file, to: dest)
                }
            }
        }

        let output = exportRoot.appendingPathComponent("Photogrammetry-\(project.id.uuidString.prefix(8)).zip")
        var coordinatorError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: capture, options: .forUploading, error: &coordinatorError) { zipped in
            do { try fm.copyItem(at: zipped, to: output) } catch { copyError = error }
        }
        if let error = coordinatorError ?? (copyError as NSError?) {
            throw error
        }
        try? fm.removeItem(at: capture)
        return output
    }

    /// Removes temporary checkpoint artifacts after successful reconstruction while preserving `images/` and `model.usdz`.
    static func cleanupCheckpoints(for project: PhotogrammetryProject, baseRoot: URL? = nil) {
        let checkpoints = project.checkpointsDirectory(in: baseRoot)
        if FileManager.default.fileExists(atPath: checkpoints.path) {
            try? FileManager.default.removeItem(at: checkpoints)
        }
    }
}
