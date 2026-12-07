import XCTest
import CoreImage
import CoreLocation
import CoreVideo
import PDFKit
import UIKit
import simd
@testable import LiDARScanner

final class ScanTests: XCTestCase {
    private func project() -> GaussianProject {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        return GaussianProject(id: UUID(), startedAt: date, updatedAt: date, appVersion: "1.2.0", appBuild: "4",
                               device: "test-device", operatingSystem: "18.0")
    }
    private func frame() -> GaussianFrame {
        GaussianFrame(file_path: "images/frame_000000.jpg", w: 1920, h: 1440,
            fl_x: 1000, fl_y: 1001, cx: 960, cy: 720,
            transform_matrix: [[1,0,0,1], [0,1,0,2], [0,0,1,3], [0,0,0,1]],
            timestamp: 12.5, savedAt: Date(timeIntervalSince1970: 1_790_000_000), sha256: "fixture")
    }

    func testFrameSelectionKeepsFirstAndDistinctPoses() {
        let identity = matrix_identity_float4x4
        XCTAssertTrue(GaussianCapture.needsView(identity, after: nil))
        XCTAssertFalse(GaussianCapture.needsView(identity, after: identity))
        var moved = identity; moved.columns.3.x = 0.03
        XCTAssertTrue(GaussianCapture.needsView(moved, after: identity))
        let rotated = simd_float4x4(simd_quatf(angle: 0.1, axis: SIMD3(0, 1, 0)))
        XCTAssertTrue(GaussianCapture.needsView(rotated, after: identity))
    }

    func testDatasetPreservesSensorIntrinsicsAndRowMajorPose() throws {
        let manifest = GaussianDatasetManifest(ply_file_path: "points3D.ply", frames: [frame()])
        let data = try GaussianStore.encoder.encode(manifest)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let frames = try XCTUnwrap(json["frames"] as? [[String: Any]])
        XCTAssertEqual(json["camera_model"] as? String, "OPENCV")
        XCTAssertEqual(frames[0]["fl_x"] as? Double, 1000)
        XCTAssertEqual(frames[0]["transform_matrix"] as? [[Double]], [[1,0,0,1], [0,1,0,2], [0,0,1,3], [0,0,0,1]])
    }

    func testRecordedProfileSurvivesRoundTripWithoutReplacingDefaults() throws {
        var profile = GaussianProfile.automatic(frames: [frame()])
        profile.imageCacheMB = 256; profile.shDegree = 1
        let decoded = try GaussianStore.decoder.decode(GaussianProfile.self, from: GaussianStore.encoder.encode(profile))
        XCTAssertEqual(decoded, profile)
        XCTAssertEqual(GaussianProcessor.configuration(decoded).shDegree, 1)
        XCTAssertEqual(decoded.downscaleFactor, 2)
        XCTAssertGreaterThan(decoded.iterations, decoded.stopDensifyAt)
    }

    func testRecoveryUsesLastDurableCheckpointAndMaintainsAuditChain() throws {
        let p = project(); defer { try? FileManager.default.removeItem(at: p.directory) }
        var store: GaussianStore? = try GaussianStore(project: p)
        store?.project.phase = .training; store?.project.iteration = 145; store?.project.checkpointIteration = 100
        try store?.event("fixture_checkpoint", ["iteration": "100"]); try store?.save()
        let saved = try XCTUnwrap(store?.project); store = nil
        let recovered = try GaussianStore(project: saved, opening: true)
        XCTAssertEqual(recovered.project.phase, .paused)
        XCTAssertEqual(recovered.project.iteration, 100)
        XCTAssertNotNil(recovered.project.recoveryNote)
        let data = try Data(contentsOf: p.directory.appendingPathComponent("events.jsonl"))
        let last = try XCTUnwrap(data.split(separator: 10).last)
        let record = try GaussianStore.decoder.decode(GaussianStore.Record.self, from: Data(last))
        XCTAssertEqual(record.event.kind, "recovered")
        XCTAssertEqual(record.sha256, recovered.project.auditHead)
    }

    func testIncompleteFinalJournalLineIsReportedAndEarlierCorruptionRejected() throws {
        let p = project(); defer { try? FileManager.default.removeItem(at: p.directory) }
        var store: GaussianStore? = try GaussianStore(project: p)
        store?.project.phase = .captured; try store?.save()
        let saved = try XCTUnwrap(store?.project); store = nil
        let url = p.directory.appendingPathComponent("events.jsonl")
        let file = try FileHandle(forWritingTo: url); try file.seekToEnd(); try file.write(contentsOf: Data("{partial".utf8)); try file.close()
        var reopened: GaussianStore? = try GaussianStore(project: saved, opening: true)
        XCTAssertTrue(reopened?.project.recoveryNote?.contains("8 bytes") == true)
        reopened = nil
        var text = try String(contentsOf: url, encoding: .utf8)
        text = text.replacingOccurrences(of: "capture_created", with: "capture_changed")
        try text.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try GaussianStore(project: saved, opening: true))
    }

    func testChangedInputIsRejectedBeforeTraining() throws {
        var p = project(); defer { try? FileManager.default.removeItem(at: p.directory) }
        p.frames = [frame()]
        let store = try GaussianStore(project: p)
        try Data("changed-image".utf8).write(to: p.directory.appendingPathComponent(frame().file_path))
        XCTAssertThrowsError(try store.validateInputs())
    }

    func testPLYTruncationIsRejected() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ply")
        defer { try? FileManager.default.removeItem(at: url) }
        var data = Data("ply\nformat binary_little_endian 1.0\nelement vertex 2\nproperty float x\nend_header\n".utf8)
        data.append(Data(repeating: 0, count: 8)); try data.write(to: url)
        XCTAssertNoThrow(try GaussianProcessor.validatePLY(url, expected: 2))
        data.removeLast(); try data.write(to: url)
        XCTAssertThrowsError(try GaussianProcessor.validatePLY(url, expected: 2))
    }

    func testReportReflectsPartialStateAndPDFContainsFinalPage() throws {
        var p = project(); p.phase = .paused; p.frames = [frame()]; p.profile = .automatic(frames: p.frames)
        p.iteration = 100; p.checkpointIteration = 100; p.decisions = ["saved": 1, "interval": 20]
        let paragraphs = ScanReport.gaussianParagraphs(p)
        let body = paragraphs.joined(separator: "\n")
        XCTAssertTrue(body.contains(p.id.uuidString)); XCTAssertTrue(body.contains("100")); XCTAssertTrue(body.contains(p.phase.title))
        let url = try ScanReport.pdf(paragraphs: paragraphs + ["FINAL-RECORD-TEST"], name: "Test")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let document = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertGreaterThan(document.pageCount, 1)
        XCTAssertTrue(document.string?.contains("FINAL-RECORD-TEST") == true)
        XCTAssertTrue(document.string?.contains(p.id.uuidString) == true)
    }

    func testCaptureExportProducesZIP() throws {
        let p = project(); defer { try? FileManager.default.removeItem(at: p.directory) }
        let store = try GaussianStore(project: p); try store.saveDataset()
        let zip = try store.exportInputs(); defer { try? FileManager.default.removeItem(at: zip.deletingLastPathComponent()) }
        let bytes = try Data(contentsOf: zip)
        XCTAssertEqual(Array(bytes.prefix(4)), [0x50, 0x4b, 0x03, 0x04])
    }

    func testTorchServiceInitializationAndSafeFallback() {
        let torch = TorchService.shared
        XCTAssertFalse(torch.isOn)
        torch.setTorch(on: true, level: 0.8)
        if !torch.isAvailable {
            XCTAssertFalse(torch.isOn)
        }
        torch.toggle()
        torch.turnOff()
        XCTAssertFalse(torch.isOn)
    }

    func testParsePLYHeaderAndPreviewPoints() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let plyContent = """
        ply
        format ascii 1.0
        element vertex 3
        property float x
        property float y
        property float z
        property uchar red
        property uchar green
        property uchar blue
        end_header
        1.0 2.0 3.0 255 0 0
        4.0 5.0 6.0 0 255 0
        7.0 8.0 9.0 0 0 255
        """
        let plyURL = tempDir.appendingPathComponent("test.ply")
        try plyContent.write(to: plyURL, atomically: true, encoding: .utf8)

        let parsed = try XCTUnwrap(ScanImporter.parsePLYHeader(from: plyURL))
        XCTAssertEqual(parsed.vertexCount, 3)
        XCTAssertFalse(parsed.isBinary)
        XCTAssertTrue(parsed.hasColor)

        let points = ScanImporter.readPreviewPoints(from: plyURL, maxPoints: 10)
        XCTAssertEqual(points.count, 3)
        XCTAssertEqual(points[0].x, 1.0)
        XCTAssertEqual(points[0].r, 255)
    }

    func testImportScanPLYCreatesCompliantSavedScan() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let plyContent = """
        ply
        format ascii 1.0
        element vertex 2
        property float x
        property float y
        property float z
        end_header
        0.5 1.0 1.5
        2.0 2.5 3.0
        """
        let sourceURL = tempDir.appendingPathComponent("imported_cloud.ply")
        try plyContent.write(to: sourceURL, atomically: true, encoding: .utf8)

        let saved = try ScanImporter.importScan(from: sourceURL)
        defer { try? FileManager.default.removeItem(at: saved.directory) }

        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.url(for: .asciiPLY).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.url(for: .binaryPLY).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.metadataURL.path))
        XCTAssertEqual(saved.metadata.pointCount, 2)
        XCTAssertEqual(saved.metadata.title, "imported_cloud")
        XCTAssertTrue(try ScanStorage.list().contains(where: { $0.id == saved.id }))
        XCTAssertEqual(ScanStorage.readPreview(for: saved).count, 2)
    }

    func testBinaryPLYWithNegativeCoordinatesAndPackedRGBParsesCorrectly() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 15-byte packed stride (float x,y,z + uchar r,g,b) with negative coordinates producing bytes >= 0x80
        var data = Data("""
        ply\r
        format binary_little_endian 1.0\r
        element vertex 2\r
        property float x\r
        property float y\r
        property float z\r
        property uchar red\r
        property uchar green\r
        property uchar blue\r
        end_header\r\n
        """.utf8)
        func appendLE(_ value: Float) {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        appendLE(-1.2345); appendLE(-2.5); appendLE(3.25)
        data.append(contentsOf: [10, 20, 30])
        appendLE(4.5); appendLE(5.5); appendLE(-6.75)
        data.append(contentsOf: [200, 100, 50])

        let plyURL = tempDir.appendingPathComponent("packed_negative.ply")
        try data.write(to: plyURL)

        let header = try XCTUnwrap(ScanImporter.parsePLYHeader(from: plyURL))
        XCTAssertEqual(header.vertexCount, 2)
        XCTAssertTrue(header.isBinary)
        XCTAssertTrue(header.hasColor)

        let pts = ScanImporter.readPreviewPoints(from: plyURL, maxPoints: 10)
        XCTAssertEqual(pts.count, 2)
        XCTAssertEqual(pts[0].x, -1.2345, accuracy: 0.0001)
        XCTAssertEqual(pts[0].y, 3.25, accuracy: 0.0001)
        XCTAssertEqual(pts[0].z, 2.5, accuracy: 0.0001)
        XCTAssertEqual(pts[0].r, 10)
        XCTAssertEqual(pts[1].x, 4.5, accuracy: 0.0001)
        XCTAssertEqual(pts[1].g, 100)
    }

    func testASCIIPLYAndXYZMultipleWhitespaceParsing() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let plyURL = tempDir.appendingPathComponent("spaced.ply")
        try """
        ply
        format ascii 1.0
        element vertex 2
        property float x
        property float y
        property float z
        property uchar red
        property uchar green
        property uchar blue
        end_header
          1.0   2.0\t3.0  12 34 56
        -1.0  0.5  -2.5  255 128 0
        """.write(to: plyURL, atomically: true, encoding: .utf8)

        let plyPoints = ScanImporter.readPoints(from: plyURL, maxPoints: nil)
        XCTAssertEqual(plyPoints.count, 2)
        XCTAssertEqual(plyPoints[0].r, 12)
        XCTAssertEqual(plyPoints[1].x, -1.0)

        let xyzURL = tempDir.appendingPathComponent("spaced.xyz")
        try """
        # Header comment
        1.5   -2.5   3.5
          4.0\t5.0  -6.0
        """.write(to: xyzURL, atomically: true, encoding: .utf8)

        let savedXYZ = try ScanImporter.importScan(from: xyzURL)
        defer { try? FileManager.default.removeItem(at: savedXYZ.directory) }
        XCTAssertEqual(savedXYZ.existingFormats, [.xyz])
        XCTAssertTrue(try ScanStorage.list().contains(where: { $0.id == savedXYZ.id }))
        let loaded = ScanStorage.readAllPoints(for: savedXYZ)
        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(loaded[0].x, 1.5, accuracy: 0.001)
    }

    func testImportZIPArchivePointCloudAndGaussianProject() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = tempDir.appendingPathComponent("BundleFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let plyURL = folder.appendingPathComponent("zipped.ply")
        try """
        ply
        format ascii 1.0
        element vertex 2
        property float x
        property float y
        property float z
        end_header
        1 2 3
        4 5 6
        """.write(to: plyURL, atomically: true, encoding: .utf8)

        let zipURL = tempDir.appendingPathComponent("Bundle.zip")
        var coordError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordError) { producedZip in
            do { try FileManager.default.copyItem(at: producedZip, to: zipURL) } catch { copyError = error }
        }
        if let err = coordError ?? (copyError as NSError?) { throw err }

        let importedCloud = try ScanImporter.importScan(from: zipURL)
        defer { try? FileManager.default.removeItem(at: importedCloud.directory) }
        XCTAssertEqual(importedCloud.metadata.title, "zipped")
        XCTAssertEqual(ScanStorage.readAllPoints(for: importedCloud).count, 2)

        // Also test Gaussian capture ZIP export -> delete original -> re-import into GaussianStore
        let p = project()
        let store = try GaussianStore(project: p)
        try store.saveDataset()
        let captureZIP = try store.exportInputs()
        defer { try? FileManager.default.removeItem(at: captureZIP.deletingLastPathComponent()) }
        try? FileManager.default.removeItem(at: GaussianStore.root)

        let reimported = try GaussianStore.importProject(from: captureZIP)
        defer { try? FileManager.default.removeItem(at: reimported.directory) }
        XCTAssertEqual(reimported.id, p.id)
        XCTAssertTrue(try GaussianStore.list().contains(where: { $0.id == p.id }))
    }

    func testZipPathTraversalIsRejected() throws {
        let name = Data("../evil.ply".utf8)
        var local = Data()
        func appendLE16(_ d: inout Data, _ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func appendLE32(_ d: inout Data, _ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }

        appendLE32(&local, 0x0403_4b50)
        appendLE16(&local, 20); appendLE16(&local, 0); appendLE16(&local, 0)
        appendLE16(&local, 0); appendLE16(&local, 0)
        appendLE32(&local, 0); appendLE32(&local, 0); appendLE32(&local, 0)
        appendLE16(&local, UInt16(name.count)); appendLE16(&local, 0)
        local.append(name)

        let cdOffset = UInt32(local.count)
        var cd = Data()
        appendLE32(&cd, 0x0201_4b50)
        appendLE16(&cd, 20); appendLE16(&cd, 20); appendLE16(&cd, 0); appendLE16(&cd, 0)
        appendLE16(&cd, 0); appendLE16(&cd, 0)
        appendLE32(&cd, 0); appendLE32(&cd, 0); appendLE32(&cd, 0)
        appendLE16(&cd, UInt16(name.count)); appendLE16(&cd, 0); appendLE16(&cd, 0)
        appendLE16(&cd, 0); appendLE16(&cd, 0); appendLE32(&cd, 0); appendLE32(&cd, 0)
        cd.append(name)

        var eocd = Data()
        appendLE32(&eocd, 0x0605_4b50)
        appendLE16(&eocd, 0); appendLE16(&eocd, 0)
        appendLE16(&eocd, 1); appendLE16(&eocd, 1)
        appendLE32(&eocd, UInt32(cd.count)); appendLE32(&eocd, cdOffset); appendLE16(&eocd, 0)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let zipURL = tempDir.appendingPathComponent("traversal.zip")
        try (local + cd + eocd).write(to: zipURL)

        XCTAssertThrowsError(try ZipArchive.extract(from: zipURL, to: tempDir.appendingPathComponent("out")))
    }

    func testScanModelModeSwitchingPreservesSessionWhenNoPoints() {
        let model = ScanModel()
        XCTAssertFalse(model.sessionClosed)
        XCTAssertEqual(model.pointCount, 0)
        model.leaveMode()
        XCTAssertFalse(model.sessionClosed)
        model.enterMode()
        XCTAssertFalse(model.sessionClosed)
        XCTAssertFalse(model.isBusy)
        XCTAssertFalse(model.isRecording)
    }

    func testGaussianModelResilienceWhenStoreNil() {
        let model = GaussianModel()
        XCTAssertFalse(model.isBusy)
        XCTAssertFalse(model.processingActive)
        model.resume()
        XCTAssertFalse(model.isBusy)
        XCTAssertFalse(model.processingActive)
        model.share(.scene)
        XCTAssertFalse(model.isBusy)
        model.leaveMode()
        XCTAssertFalse(model.cameraReady)
        model.enterMode()
        XCTAssertFalse(model.isBusy)
    }

    func testSettingsRemainConfigurable() {
        let model = ScanModel()
        model.settings.voxelCentimeters = 2.0
        XCTAssertEqual(model.settings.voxelCentimeters, 2.0)
        model.exportFormat = .asciiPLY
        XCTAssertEqual(model.exportFormat, .asciiPLY)
        XCTAssertFalse(model.isBusy)
        XCTAssertFalse(model.isRecording)
    }

    func testPointCloudReportGeneration() throws {
        let metadata = ScanMetadata(
            schemaVersion: 1, appVersion: "1.2.0", appBuild: "4", scanID: UUID(),
            title: "Test Scan", startedAt: Date(), savedAt: Date(), pointCount: 1500,
            acceptedSamples: 1500, processedFrames: 30, activeSeconds: 12.5,
            settings: ScanSettings(), deviceModel: "iPhone", systemVersion: "18.0",
            depthWidth: 256, depthHeight: 192, unit: "metre",
            coordinateSystem: "Local", arkitToExportRowMajor: [1,0,0,0, 0,0,-1,0, 0,1,0,0, 0,0,0,1],
            depthSource: "ARFrame.sceneDepth", confidenceMeaning: "0,1,2",
            pointSelection: "voxel", colorSource: "camera", sessionNote: "Test note"
        )
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let saved = SavedScan(directory: dir, metadata: metadata)
        let url = try ScanReport.pointCloud(saved)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let doc = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertGreaterThan(doc.pageCount, 0)
        XCTAssertTrue(doc.string?.contains("Test Scan") == true)
    }

    func testEnglishAndGermanLocalizationsAreCompleteAndLoadable() throws {
        let bundle = Bundle.main
        XCTAssertTrue(bundle.localizations.contains("en"), "Missing en localization in app bundle")
        XCTAssertTrue(bundle.localizations.contains("de"), "Missing de localization in app bundle")

        let enPath = try XCTUnwrap(bundle.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: "en"))
        let dePath = try XCTUnwrap(bundle.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: "de"))
        let enDict = try XCTUnwrap(NSDictionary(contentsOfFile: enPath) as? [String: String])
        let deDict = try XCTUnwrap(NSDictionary(contentsOfFile: dePath) as? [String: String])

        XCTAssertFalse(enDict.isEmpty)
        XCTAssertEqual(Set(enDict.keys), Set(deDict.keys))

        XCTAssertEqual(deDict["%@ / %@ points"], "%@ / %@ Punkte")
        XCTAssertEqual(deDict["Rotate with One Finger · Pinch to Zoom"], "Drehen mit einem Finger · Aufziehen zum Zoomen")
        XCTAssertEqual(deDict["Preview points: %@ of %@. The export contains all points."], "Punkte in der Vorschau: %@ von %@. Export enthält alle Punkte.")
        XCTAssertEqual(deDict["About & Credits"], "Über & Danksagung")
        XCTAssertEqual(deDict["Language"], "Sprache")
    }

    func testLanguageManagerSwitchesBetweenGermanAndEnglish() {
        let manager = LanguageManager.shared
        let previous = manager.selection
        defer { manager.selection = previous }

        manager.selection = .german
        XCTAssertEqual(LanguageManager.string("Settings"), "Einstellungen")
        XCTAssertEqual(LanguageManager.string("Language"), "Sprache")
        XCTAssertEqual(L10nPhrase("Imported scan: %@", ["Test"]).localized, "Scan importiert: Test")

        manager.selection = .english
        XCTAssertEqual(LanguageManager.string("Settings"), "Settings")
        XCTAssertEqual(LanguageManager.string("Language"), "Language")
        XCTAssertEqual(L10nPhrase("Imported scan: %@", ["Test"]).localized, "Imported scan: Test")
    }

    func testScanSettingsBackwardCompatibleDecoding() throws {
        let legacyJSON = #"{"voxelCentimeters":2,"maxDepth":3,"minConfidence":2,"pixelStep":4,"maxPoints":500000}"#
        let decoded = try JSONDecoder().decode(ScanSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.voxelCentimeters, 2)
        XCTAssertEqual(decoded.maxDepth, 3)
        XCTAssertEqual(decoded.minConfidence, 2)
        XCTAssertEqual(decoded.pixelStep, 4)
        XCTAssertEqual(decoded.maxPoints, 500_000)
        XCTAssertTrue(decoded.recordLocation)
        XCTAssertTrue(decoded.saveImages)

        var custom = ScanSettings()
        custom.recordLocation = false
        custom.saveImages = false
        let roundtrip = try JSONDecoder().decode(ScanSettings.self, from: JSONEncoder().encode(custom))
        XCTAssertFalse(roundtrip.recordLocation)
        XCTAssertFalse(roundtrip.saveImages)
    }

    func testAllExportFormatsHaveDistinctIDsAndFileNames() {
        XCTAssertEqual(ExportFormat.allCases.count, 7)
        XCTAssertEqual(Set(ExportFormat.allCases.map(\.rawValue)).count, 7)
        XCTAssertEqual(Set(ExportFormat.allCases.map(\.fileName)).count, 7)
        XCTAssertEqual(ExportFormat.csv.fileName, "points.csv")
        XCTAssertEqual(ExportFormat.las.fileName, "points.las")
        XCTAssertEqual(ExportFormat.laz.fileName, "points.laz")
        XCTAssertEqual(ExportFormat.e57.fileName, "points.e57")
    }

    func testCSVReadAndGroundControlPointsPersistenceAndReport() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let csvURL = tempDir.appendingPathComponent("points.csv")
        let csvContent = "x,y,z,red,green,blue,confidence\n1.500,-2.000,0.750,255,128,64,2\n-0.250,3.000,1.250,10,20,30,1\n"
        try csvContent.write(to: csvURL, atomically: true, encoding: .utf8)

        let points = ScanImporter.readPoints(from: csvURL, formatHint: .csv, maxPoints: nil)
        XCTAssertEqual(points.count, 2)
        XCTAssertEqual(points[0].x, 1.5, accuracy: 0.001)
        XCTAssertEqual(points[0].y, 0.75, accuracy: 0.001)
        XCTAssertEqual(points[0].z, 2.0, accuracy: 0.001)
        XCTAssertEqual(points[0].r, 255)
        XCTAssertEqual(points[0].confidence, 2)

        let gcp = GroundControlPoint.fromARKit(
            SIMD3<Float>(points[0].x, points[0].y, points[0].z),
            label: "GCP-1",
            targetX: 602_500.125,
            targetY: 5_340_120.5,
            targetZ: 172.4,
            coordinateSystem: "EPSG:31256",
            note: "Trench NW"
        )
        XCTAssertEqual(gcp.localX, 1.5, accuracy: 0.001)
        XCTAssertEqual(gcp.localY, -2.0, accuracy: 0.001)
        XCTAssertEqual(gcp.localZ, 0.75, accuracy: 0.001)
        XCTAssertEqual(gcp.arkitPosition.x, points[0].x, accuracy: 0.001)
        XCTAssertEqual(gcp.arkitPosition.y, points[0].y, accuracy: 0.001)
        XCTAssertEqual(gcp.arkitPosition.z, points[0].z, accuracy: 0.001)

        let loc = GeoLocation(latitude: 48.210033, longitude: 16.363449, altitude: 171.2,
                              horizontalAccuracy: 3.5, verticalAccuracy: 4.0, heading: 92.5,
                              timestamp: Date(timeIntervalSince1970: 1_790_000_000))
        XCTAssertTrue(loc.formattedCoordinates.contains("48.210033"))

        let meta = ScanMetadata(
            schemaVersion: 1, appVersion: "1.2.0", appBuild: "4", scanID: UUID(),
            title: "Trench A", startedAt: Date(), savedAt: Date(), pointCount: 2,
            acceptedSamples: 2, processedFrames: 1, activeSeconds: 1.0,
            settings: ScanSettings(), deviceModel: "iPad", systemVersion: "18.0",
            depthWidth: 256, depthHeight: 192, unit: "metre",
            coordinateSystem: "Local", arkitToExportRowMajor: [1,0,0,0, 0,0,-1,0, 0,1,0,0, 0,0,0,1],
            depthSource: "ARFrame.sceneDepth", confidenceMeaning: "0,1,2",
            pointSelection: "voxel", colorSource: "camera", sessionNote: "Field test",
            location: loc
        )
        let saved = SavedScan(directory: tempDir, metadata: meta)
        let updated = try ScanStorage.updateGroundControlPoints(for: saved, points: [gcp])
        XCTAssertTrue(updated.hasGCPs)
        XCTAssertTrue(FileManager.default.fileExists(atPath: updated.gcpCSVURL.path))
        let gcpCSVText = try String(contentsOf: updated.gcpCSVURL, encoding: .utf8)
        XCTAssertTrue(gcpCSVText.contains("GCP-1,1.500000,-2.000000,0.750000"))
        XCTAssertTrue(gcpCSVText.contains("EPSG:31256"))

        let reportURL = try ScanReport.pointCloud(updated)
        defer { try? FileManager.default.removeItem(at: reportURL.deletingLastPathComponent()) }
        let doc = try XCTUnwrap(PDFDocument(url: reportURL))
        let pdfText = doc.string ?? ""
        XCTAssertTrue(pdfText.contains("48.210033"))
        XCTAssertTrue(pdfText.contains("GCP-1"))
    }

    func testAnnotationsGeometryTagsExportPersistenceAndReport() throws {
        // Horizontal and tilted 3D polygons (4 x 2 m -> 12 m perimeter, 8 m²; 3 x 2 m -> 10 m, 6 m²)
        let flatVerts = [
            SIMD3<Float>(0, 1.0, 0),
            SIMD3<Float>(4.0, 1.0, 0),
            SIMD3<Float>(4.0, 1.0, -2.0),
            SIMD3<Float>(0, 1.0, -2.0)
        ].map { AnnotationPoint3D.fromARKit($0) }
        XCTAssertEqual(AnnotationGeometryHelper.perimeter(flatVerts), 12.0, accuracy: 0.001)
        XCTAssertEqual(AnnotationGeometryHelper.area(flatVerts), 8.0, accuracy: 0.001)

        let wallVerts = [
            SIMD3<Float>(0, 0, 0),
            SIMD3<Float>(3.0, 0, 0),
            SIMD3<Float>(3.0, 2.0, 0),
            SIMD3<Float>(0, 2.0, 0)
        ].map { AnnotationPoint3D.fromARKit($0) }
        XCTAssertEqual(AnnotationGeometryHelper.perimeter(wallVerts), 10.0, accuracy: 0.001)
        XCTAssertEqual(AnnotationGeometryHelper.area(wallVerts), 6.0, accuracy: 0.001)

        // Normalized tags deduplicate case-insensitively and trim hashes/whitespace
        let cleanTags = CloudAnnotation.normalizedTags([" #Wall ", "wall", "Trench A", ""])
        XCTAssertEqual(cleanTags, ["Wall", "Trench A"])

        // Legacy "rectangle" JSON decodes cleanly as .polygon
        let legacyDecoded = try JSONDecoder().decode(CloudAnnotationGeometryType.self, from: Data(#""rectangle""#.utf8))
        XCTAssertEqual(legacyDecoded, .polygon)

        let pointAnn = CloudAnnotation(
            title: "Coin Find",
            type: .point,
            vertices: [AnnotationPoint3D(x: 1.25, y: 2.5, z: -0.3)],
            tags: ["Find", "Trench A"],
            color: .gold,
            note: "Bronze follis"
        )
        let polyAnn = CloudAnnotation(
            title: "Pit 4",
            type: .polygon,
            vertices: [
                AnnotationPoint3D(x: 0, y: 0, z: 0),
                AnnotationPoint3D(x: 2, y: 0, z: 0),
                AnnotationPoint3D(x: 2, y: 2, z: 0),
                AnnotationPoint3D(x: 0, y: 2, z: 0)
            ],
            tags: ["Pit"],
            color: .amber,
            note: "Dark fill"
        )
        let wallPolyAnn = CloudAnnotation(
            title: "Wall Section",
            type: .polygon,
            vertices: wallVerts,
            tags: cleanTags,
            color: .cyan
        )

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ScanAnnotations-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let meta = ScanMetadata(
            schemaVersion: 1, appVersion: "1.3.0", appBuild: "5", scanID: UUID(),
            title: "Annotation Test", startedAt: Date(), savedAt: Date(), pointCount: 100,
            acceptedSamples: 100, processedFrames: 1, activeSeconds: 1.0,
            settings: ScanSettings(), deviceModel: "iPad", systemVersion: "18.0",
            depthWidth: 256, depthHeight: 192, unit: "metre",
            coordinateSystem: "Local", arkitToExportRowMajor: [1,0,0,0, 0,0,-1,0, 0,1,0,0, 0,0,0,1],
            depthSource: "ARFrame.sceneDepth", confidenceMeaning: "0,1,2",
            pointSelection: "voxel", colorSource: "camera", sessionNote: ""
        )
        let saved = SavedScan(directory: tempDir, metadata: meta)
        let updated = try ScanStorage.updateAnnotations(for: saved, annotations: [pointAnn, polyAnn, wallPolyAnn])
        XCTAssertTrue(updated.hasAnnotations)
        XCTAssertTrue(FileManager.default.fileExists(atPath: updated.annotationsGeoJSONURL.path))

        // GeoJSON export contains 3D features and metadata tags
        let geoText = try String(contentsOf: updated.annotationsGeoJSONURL, encoding: .utf8)
        XCTAssertTrue(geoText.contains("\"FeatureCollection\""))
        XCTAssertTrue(geoText.contains("\"Coin Find\""))
        XCTAssertTrue(geoText.contains("\"Pit 4\""))
        XCTAssertTrue(geoText.contains("\"Wall Section\""))

        // CSV export contains 3D WKT POINT Z and POLYGON Z geometries
        let csvText = String(decoding: AnnotationExporter.csvData(for: [pointAnn, polyAnn, wallPolyAnn]), as: UTF8.self)
        XCTAssertTrue(csvText.contains("POINT Z ("))
        XCTAssertTrue(csvText.contains("POLYGON Z (("))
        XCTAssertTrue(csvText.contains("Find; Trench A"))

        // DXF export assigns tag layers and creates 3D POLYLINE + POINT entities
        let dxfText = String(decoding: AnnotationExporter.dxfData(for: [pointAnn, polyAnn, wallPolyAnn]), as: UTF8.self)
        XCTAssertTrue(dxfText.contains("ENTITIES"))
        XCTAssertTrue(dxfText.contains("POLYLINE"))
        XCTAssertTrue(dxfText.contains("\nFind\n"))
        XCTAssertTrue(dxfText.contains("EOF"))

        // PDF report summarizes annotations
        let reportURL = try ScanReport.pointCloud(updated)
        defer { try? FileManager.default.removeItem(at: reportURL.deletingLastPathComponent()) }
        let doc = try XCTUnwrap(PDFDocument(url: reportURL))
        let pdfText = doc.string ?? ""
        XCTAssertTrue(pdfText.contains("Coin Find"))
        XCTAssertTrue(pdfText.contains("Pit 4"))

        // Gaussian project annotation persistence, GeoJSON export & PDF report
        let project = GaussianProject(
            id: UUID(),
            startedAt: Date(),
            updatedAt: Date(),
            appVersion: "1.3.0",
            appBuild: "5",
            device: "iPad16,6",
            operatingSystem: "18.0",
            annotations: [pointAnn, polyAnn]
        )
        let gaussianGeoJSON = String(
            decoding: try AnnotationExporter.geoJSONData(for: [pointAnn, polyAnn], exportMetadata: AnnotationExportMetadata(gaussian: project)),
            as: UTF8.self
        )
        XCTAssertTrue(gaussianGeoJSON.contains("\"FeatureCollection\""))
        XCTAssertTrue(gaussianGeoJSON.contains("\"Coin Find\""))

        let gaussianReportURL = try ScanReport.gaussian(project)
        defer { try? FileManager.default.removeItem(at: gaussianReportURL.deletingLastPathComponent()) }
        let gDoc = try XCTUnwrap(PDFDocument(url: gaussianReportURL))
        let gPdfText = gDoc.string ?? ""
        XCTAssertTrue(gPdfText.contains("Coin Find"))
        XCTAssertTrue(gPdfText.contains("LiDAR Scanner App for iPhone and iPad"))
    }

    func testReportPDFAndDOCXFormattingImagesAndLanguage() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Save a small real PLY so preview images are rendered inside both PDF and DOCX
        let ply = """
        ply
        format ascii 1.0
        element vertex 4
        property float x
        property float y
        property float z
        property uchar red
        property uchar green
        property uchar blue
        end_header
        0.0 0.0 0.0 255 80 60
        1.0 0.0 0.2 80 255 80
        1.0 1.0 0.5 60 120 255
        0.0 1.0 0.1 240 220 40
        """
        try ply.write(to: dir.appendingPathComponent("points.ply"), atomically: true, encoding: .utf8)

        let ann = CloudAnnotation(
            title: "Fundstelle ÄÖÜ",
            type: .point,
            vertices: [AnnotationPoint3D(x: 0.5, y: 0.5, z: 0.2)],
            tags: ["Keramik"],
            color: .lime,
            note: "Randscherbe"
        )
        let meta = ScanMetadata(
            schemaVersion: 1, appVersion: "1.3.0", appBuild: "5", scanID: UUID(), title: "Schnitt 1 · Östliche Mauer",
            startedAt: Date(), savedAt: Date(), pointCount: 4, acceptedSamples: 4, processedFrames: 2,
            activeSeconds: 3.4, settings: ScanSettings(), deviceModel: "iPad16,6", systemVersion: "18.0",
            depthWidth: 256, depthHeight: 192, unit: "metre",
            coordinateSystem: "Local right-handed Cartesian; Z up",
            arkitToExportRowMajor: [1,0,0,0, 0,0,-1,0, 0,1,0,0, 0,0,0,1],
            depthSource: "ARFrame.sceneDepth", confidenceMeaning: "0/1/2",
            pointSelection: "voxel", colorSource: "RGB", sessionNote: "Pause",
            groundControlPoints: [GroundControlPoint(label: "GCP-1", localX: 0, localY: 0, localZ: 0)],
            annotations: [ann]
        )
        try GaussianStore.encoder.encode(meta).write(to: dir.appendingPathComponent("metadata.json"))
        let scan = SavedScan(directory: dir, metadata: meta)

        let previousLang = LanguageManager.shared.selection
        defer { LanguageManager.shared.selection = previousLang }

        // Test German report (PDF + DOCX)
        LanguageManager.shared.selection = .german
        let pdfURL = try ScanReport.pointCloud(scan, format: .pdf)
        defer { try? FileManager.default.removeItem(at: pdfURL.deletingLastPathComponent()) }
        let pdfDoc = try XCTUnwrap(PDFDocument(url: pdfURL))
        XCTAssertGreaterThanOrEqual(pdfDoc.pageCount, 1)
        let pdfText = pdfDoc.string ?? ""
        XCTAssertTrue(pdfText.contains("Fundstelle ÄÖÜ"))
        XCTAssertTrue(pdfText.contains("Visuelle Ergebnisse"))
        XCTAssertTrue(pdfText.contains("LiDAR Scanner App for iPhone and iPad"))

        let docxURL = try ScanReport.pointCloud(scan, format: .docx)
        defer { try? FileManager.default.removeItem(at: docxURL.deletingLastPathComponent()) }
        XCTAssertEqual(docxURL.pathExtension, "docx")

        let extractedDir = dir.appendingPathComponent("docx_unzipped", isDirectory: true)
        try ZipArchive.extract(from: docxURL, to: extractedDir)
        let docXML = try String(contentsOf: extractedDir.appendingPathComponent("word/document.xml"), encoding: .utf8)
        XCTAssertTrue(docXML.contains("Fundstelle ÄÖÜ"))
        XCTAssertTrue(docXML.contains("PUNKTWOLKE"))
        XCTAssertTrue(docXML.contains("Visuelle Ergebnisse"))
        XCTAssertTrue(docXML.contains("Schnitt 1 · Östliche Mauer"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: extractedDir.appendingPathComponent("word/styles.xml").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: extractedDir.appendingPathComponent("word/media/figure_1.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: extractedDir.appendingPathComponent("word/media/figure_2.png").path))

        // Test English report (DOCX)
        LanguageManager.shared.selection = .english
        let enDocxURL = try ScanReport.pointCloud(scan, format: .docx)
        defer { try? FileManager.default.removeItem(at: enDocxURL.deletingLastPathComponent()) }
        let enExtractedDir = dir.appendingPathComponent("docx_en_unzipped", isDirectory: true)
        try ZipArchive.extract(from: enDocxURL, to: enExtractedDir)
        let enDocXML = try String(contentsOf: enExtractedDir.appendingPathComponent("word/document.xml"), encoding: .utf8)
        XCTAssertTrue(enDocXML.contains("POINT CLOUD"))
        XCTAssertTrue(enDocXML.contains("Visual Results"))
    }

    func testMeshPreviewParsingAndGeometryGeneration() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("MeshPreviewTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let objURL = tmp.appendingPathComponent("mesh.obj")
        // Z-up vertices (1, 2, 3), (4, 5, 6), (7, 8, 9), plus quad face
        let obj = """
        # Wavefront OBJ generated by LiDAR-Scanner
        # Units: metres, right-handed Z-up
        v 1.0 2.0 3.0
        v 4.0 5.0 6.0
        v 7.0 8.0 9.0
        v 0.0 1.0 2.0
        f 1/1/1 2/2/2 3/3/3 4/4/4
        """
        try obj.write(to: objURL, atomically: true, encoding: .utf8)

        let mesh = try XCTUnwrap(MeshPreviewData.fromOBJ(url: objURL))
        XCTAssertEqual(mesh.vertices.count, 4)
        // Expected ARKit Y-up inverse: (x, z, -y)
        XCTAssertEqual(mesh.vertices[0].x, 1.0, accuracy: 0.001)
        XCTAssertEqual(mesh.vertices[0].y, 3.0, accuracy: 0.001)
        XCTAssertEqual(mesh.vertices[0].z, -2.0, accuracy: 0.001)
        XCTAssertEqual(mesh.triangleCount, 2) // Quad fanned into 2 triangles

        let wire = MeshGeometry.makeSCNGeometry(from: mesh, wireframe: true, color: MeshGeometry.previewWireframeColor)
        let surface = MeshGeometry.makeSCNGeometry(from: mesh, wireframe: false, color: MeshGeometry.previewSurfaceColor)
        XCTAssertNotNil(wire)
        XCTAssertNotNil(surface)
        XCTAssertEqual(wire?.materials.first?.fillMode, .lines)
        XCTAssertEqual(surface?.materials.first?.fillMode, .fill)

        // Multi-format mesh exports (STL, PLY, GLB)
        let stlURL = tmp.appendingPathComponent("mesh.stl")
        try MeshExporter.write(mesh, format: .stl, to: stlURL)
        let stlData = try Data(contentsOf: stlURL)
        XCTAssertEqual(stlData.count, 84 + 2 * 50)

        let plyURL = tmp.appendingPathComponent("mesh.ply")
        try MeshExporter.write(mesh, format: .ply, to: plyURL)
        let plyData = try Data(contentsOf: plyURL)
        let plyHead = String(decoding: plyData.prefix(200), as: UTF8.self)
        XCTAssertTrue(plyHead.contains("element vertex 4"))
        XCTAssertTrue(plyHead.contains("element face 2"))

        let glbURL = tmp.appendingPathComponent("mesh.glb")
        try MeshExporter.write(mesh, format: .glb, to: glbURL)
        let glbData = try Data(contentsOf: glbURL)
        XCTAssertGreaterThan(glbData.count, 20)
        XCTAssertEqual(String(decoding: glbData.prefix(4), as: UTF8.self), "glTF")
    }

    func testAnnotationDraftVertexEditingAndDisplaySettings() {
        var vertices: [SIMD3<Float>] = [
            SIMD3<Float>(0, 0, 0),
            SIMD3<Float>(1, 0, 0),
            SIMD3<Float>(1, 0, 1)
        ]
        var selectedIndex: Int? = 1

        // Hit-test skips currently selected index 1 even if closer, allowing user to move it or pick index 2
        let picked = AnnotationDraftEditing.hitTestDraftVertex(
            at: CGPoint(x: 205, y: 102),
            vertices: vertices,
            excludingIndex: selectedIndex,
            maxScreenDistance: 28,
            project: { v in CGPoint(x: CGFloat(v.x * 200), y: CGFloat(v.z * 100)) }
        )
        XCTAssertEqual(picked, 2)

        // Tapping scene while corner 1 is selected updates corner 1 in place
        let movedPos = SIMD3<Float>(2.5, 0.2, 0.5)
        AnnotationDraftEditing.applyTap(
            point: movedPos,
            editingType: .polygon,
            draftPoints: &vertices,
            selectedVertexIndex: &selectedIndex
        )
        XCTAssertEqual(vertices.count, 3)
        XCTAssertEqual(vertices[1], movedPos)
        XCTAssertEqual(selectedIndex, 1)

        // Switching to append mode (selectedIndex = nil) adds corner 4 and does not remove below 3
        AnnotationDraftEditing.removeSelectedVertex(draftPoints: &vertices, selectedVertexIndex: &selectedIndex)
        XCTAssertEqual(vertices.count, 3) // Cannot remove below 3 corners

        selectedIndex = nil
        let fourth = SIMD3<Float>(0, 0, 1)
        AnnotationDraftEditing.applyTap(
            point: fourth,
            editingType: .polygon,
            draftPoints: &vertices,
            selectedVertexIndex: &selectedIndex
        )
        XCTAssertEqual(vertices.count, 4)
        XCTAssertEqual(vertices[3], fourth)

        // Deleting a corner when count > 3 removes it cleanly and shifts selection
        selectedIndex = 1
        AnnotationDraftEditing.removeSelectedVertex(draftPoints: &vertices, selectedVertexIndex: &selectedIndex)
        XCTAssertEqual(vertices.count, 3)
        XCTAssertEqual(selectedIndex, 1)

        // Point annotation editing replaces single point
        var ptDraft = [SIMD3<Float>(0, 0, 0)]
        var ptIdx: Int? = 0
        AnnotationDraftEditing.applyTap(
            point: movedPos,
            editingType: .point,
            draftPoints: &ptDraft,
            selectedVertexIndex: &ptIdx
        )
        XCTAssertEqual(ptDraft, [movedPos])
        XCTAssertEqual(ptIdx, 0)

        // Appearance settings persist and reset to defaults
        let settings = AnnotationDisplaySettings.shared
        defer { settings.reset() }
        settings.showAnnotations = false
        settings.symbolScale = 1.8
        settings.fillOpacity = 0.65
        XCTAssertFalse(settings.showAnnotations)
        XCTAssertEqual(settings.symbolScale, 1.8, accuracy: 0.001)
        XCTAssertEqual(settings.fillOpacity, 0.65, accuracy: 0.001)

        settings.reset()
        XCTAssertTrue(settings.showAnnotations)
        XCTAssertEqual(settings.symbolScale, 1.0, accuracy: 0.001)
        XCTAssertEqual(settings.fillOpacity, 0.28, accuracy: 0.001)
    }

    func testCRSCatalogLookupNormalizationAndSearch() throws {
        XCTAssertEqual(CRSCatalog.normalizeCode("31256"), "EPSG:31256")
        XCTAssertEqual(CRSCatalog.normalizeCode("epsg 3765"), "EPSG:3765")
        XCTAssertEqual(CRSCatalog.normalizeCode("EPSG:4326"), "EPSG:4326")
        XCTAssertEqual(CRSCatalog.normalizeCode("local"), "LOCAL")
        XCTAssertEqual(CRSCatalog.normalizeCode("   "), "")

        let austria = try XCTUnwrap(CRSCatalog.lookup("31256"))
        XCTAssertEqual(austria.code, "EPSG:31256")
        XCTAssertEqual(austria.epsgNumber, 31256)
        XCTAssertEqual(austria.unitKind, .meters)
        XCTAssertEqual(austria.ogcURN, "urn:ogc:def:crs:EPSG::31256")

        let croatia = try XCTUnwrap(CRSCatalog.lookup("EPSG:3765"))
        XCTAssertEqual(croatia.category, .croatiaBalkans)
        XCTAssertEqual(croatia.unitKind, .meters)

        XCTAssertEqual(CRSCatalog.lookup("EPSG:25833")?.unitKind, .meters)
        XCTAssertEqual(CRSCatalog.lookup("EPSG:32633")?.unitKind, .meters)
        XCTAssertEqual(CRSCatalog.lookup("EPSG:32733")?.unitKind, .meters)
        XCTAssertEqual(CRSCatalog.lookup("EPSG:4326")?.unitKind, .degrees)
        XCTAssertEqual(CRSCatalog.lookup("LOCAL")?.category, .local)

        let custom = try XCTUnwrap(CRSCatalog.lookup("6345"))
        XCTAssertEqual(custom.code, "EPSG:6345")
        XCTAssertEqual(custom.epsgNumber, 6345)

        let croatiaSearch = CRSCatalog.search("Croatia")
        XCTAssertTrue(croatiaSearch.contains(where: { $0.code == "EPSG:3765" }))
        let customSearch = CRSCatalog.search("6345")
        XCTAssertTrue(customSearch.contains(where: { $0.code == "EPSG:6345" }))
    }

    func testGCPMultiFormatExportAndRigidRegistrationMetadata() throws {
        // Known 3D rigid transformation: +90 deg rotation around +Z, plus translation (1000, 2000, 50)
        // (x, y, z) -> (-y + 1000, x + 2000, z + 50)
        func transform(_ x: Double, _ y: Double, _ z: Double) -> (Double, Double, Double) {
            (-y + 1000.0, x + 2000.0, z + 50.0)
        }

        let locals: [(String, Double, Double, Double)] = [
            ("GCP-1", 0.0, 0.0, 0.0),
            ("GCP-2", 4.0, 0.0, 0.0),
            ("GCP-3", 0.0, 3.0, 0.5),
            ("GCP-4", 2.0, 2.0, 1.0)
        ]

        let gcps: [GroundControlPoint] = locals.map { label, lx, ly, lz in
            let (tx, ty, tz) = transform(lx, ly, lz)
            return GroundControlPoint(
                label: label,
                localX: lx,
                localY: ly,
                localZ: lz,
                targetX: tx,
                targetY: ty,
                targetZ: tz,
                coordinateSystem: "31256",
                note: "Benchmark"
            )
        }

        XCTAssertEqual(gcps[0].coordinateSystem, "EPSG:31256")
        let geo = try XCTUnwrap(GCPRegistration.computeGeoreferencing(for: gcps))
        XCTAssertEqual(geo.targetCRS, "EPSG:31256")
        XCTAssertEqual(geo.targetCRSName, "MGI / Austria GK East")
        XCTAssertEqual(geo.ogcURN, "urn:ogc:def:crs:EPSG::31256")
        XCTAssertEqual(geo.controlPointCount, 4)
        XCTAssertEqual(geo.referencePointCount, 4)
        XCTAssertEqual(try XCTUnwrap(geo.rmseMeters), 0.0, accuracy: 1e-5)

        let mat = try XCTUnwrap(geo.localToTargetRowMajor)
        XCTAssertEqual(mat.count, 16)
        // Row 0: [0, -1, 0, 1000]
        XCTAssertEqual(mat[0], 0.0, accuracy: 1e-5)
        XCTAssertEqual(mat[1], -1.0, accuracy: 1e-5)
        XCTAssertEqual(mat[2], 0.0, accuracy: 1e-5)
        XCTAssertEqual(mat[3], 1000.0, accuracy: 1e-5)
        // Row 1: [1, 0, 0, 2000]
        XCTAssertEqual(mat[4], 1.0, accuracy: 1e-5)
        XCTAssertEqual(mat[5], 0.0, accuracy: 1e-5)
        XCTAssertEqual(mat[6], 0.0, accuracy: 1e-5)
        XCTAssertEqual(mat[7], 2000.0, accuracy: 1e-5)
        // Row 2: [0, 0, 1, 50]
        XCTAssertEqual(mat[8], 0.0, accuracy: 1e-5)
        XCTAssertEqual(mat[9], 0.0, accuracy: 1e-5)
        XCTAssertEqual(mat[10], 1.0, accuracy: 1e-5)
        XCTAssertEqual(mat[11], 50.0, accuracy: 1e-5)
        // Row 3: [0, 0, 0, 1]
        XCTAssertEqual(mat[15], 1.0, accuracy: 1e-5)

        // Test ScanMetadata automatic georeferencing & persistence
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("GCPFormats-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let meta = ScanMetadata(
            schemaVersion: 1, appVersion: "1.3.0", appBuild: "5", scanID: UUID(),
            title: "Georef Scan", startedAt: Date(), savedAt: Date(), pointCount: 100,
            acceptedSamples: 100, processedFrames: 10, activeSeconds: 2.0,
            settings: ScanSettings(), deviceModel: "iPad", systemVersion: "18.0",
            depthWidth: 256, depthHeight: 192, unit: "metre",
            coordinateSystem: "Local", arkitToExportRowMajor: [1,0,0,0, 0,0,-1,0, 0,1,0,0, 0,0,0,1],
            depthSource: "ARFrame.sceneDepth", confidenceMeaning: "0,1,2",
            pointSelection: "voxel", colorSource: "camera", sessionNote: ""
        )
        let saved = SavedScan(directory: tempDir, metadata: meta)
        let updated = try ScanStorage.updateGroundControlPoints(for: saved, points: gcps)
        XCTAssertEqual(updated.metadata.georeferencing?.targetCRS, "EPSG:31256")
        XCTAssertTrue(FileManager.default.fileExists(atPath: updated.gcpCSVURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: updated.gcpGeoJSONURL.path))

        // Verify CSV
        let csvText = String(decoding: GCPExporter.csvData(for: gcps), as: UTF8.self)
        XCTAssertTrue(csvText.contains("MGI / Austria GK East"))
        XCTAssertTrue(csvText.contains("POINT Z ("))

        // Verify GeoJSON
        let geoJSONData = try GCPExporter.geoJSONData(for: gcps, metadata: updated.metadata)
        let geoJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: geoJSONData) as? [String: Any])
        XCTAssertEqual(geoJSON["type"] as? String, "FeatureCollection")
        let crsObj = try XCTUnwrap(geoJSON["crs"] as? [String: Any])
        let crsProps = try XCTUnwrap(crsObj["properties"] as? [String: Any])
        XCTAssertEqual(crsProps["name"] as? String, "urn:ogc:def:crs:EPSG::31256")

        // Verify DXF
        let dxfText = String(decoding: GCPExporter.dxfData(for: gcps), as: UTF8.self)
        XCTAssertTrue(dxfText.contains("GCP_LOCAL"))
        XCTAssertTrue(dxfText.contains("GCP_TARGET"))
        XCTAssertTrue(dxfText.contains("EOF"))

        // Verify CloudCompare / Metashape TXT
        let ccText = String(decoding: GCPExporter.cloudCompareData(for: gcps), as: UTF8.self)
        XCTAssertTrue(ccText.contains("# CoordinateSystem: EPSG:31256"))
        XCTAssertTrue(ccText.contains("# Local_to_Target_Matrix_4x4"))
        XCTAssertTrue(ccText.contains("# Target_Reference_Points"))

        // Verify QGIS .points
        let qgisText = String(decoding: GCPExporter.qgisPointsData(for: gcps), as: UTF8.self)
        XCTAssertTrue(qgisText.contains("#CRS: EPSG:31256"))
        XCTAssertTrue(qgisText.contains("mapX,mapY,sourceX,sourceY,enable,dX,dY,residual"))
        XCTAssertTrue(qgisText.contains("1000.00000000,2000.00000000,0.000000,0.000000,1"))
    }

    func testGNSSLocationMapFigureAndArchiveMapItems() throws {
        let loc = GeoLocation(
            latitude: 48.208174,
            longitude: 16.373819,
            altitude: 171.5,
            horizontalAccuracy: 4.5,
            verticalAccuracy: 6.0,
            heading: 92.5,
            timestamp: Date(timeIntervalSince1970: 1_790_000_000)
        )
        XCTAssertTrue(loc.isValidCoordinate)
        XCTAssertEqual(loc.coordinate.latitude, 48.208174, accuracy: 1e-6)
        XCTAssertEqual(loc.coordinate.longitude, 16.373819, accuracy: 1e-6)
        XCTAssertEqual(loc.cardinalHeadingString, "92.5° (E)")

        let northOffset = loc.coordinateOffset(northMeters: 100.0, eastMeters: 0.0)
        XCTAssertGreaterThan(northOffset.latitude, loc.latitude)
        XCTAssertEqual(northOffset.longitude, loc.longitude, accuracy: 1e-8)

        let rayEnd = try XCTUnwrap(loc.headingRayEndCoordinate(distanceMeters: 50.0))
        XCTAssertGreaterThan(rayEnd.longitude, loc.longitude)
        XCTAssertLessThan(rayEnd.latitude, loc.latitude)

        let invalidLoc = GeoLocation(
            latitude: 120.0,
            longitude: 16.0,
            altitude: nil,
            horizontalAccuracy: 5.0,
            verticalAccuracy: nil,
            heading: nil,
            timestamp: Date()
        )
        XCTAssertFalse(invalidLoc.isValidCoordinate)
        XCTAssertNil(ReportPreviewRenderer.renderLocationMapFigure(for: invalidLoc, scanTitle: "Invalid", allowNetworkSnapshot: false))

        let fig = try XCTUnwrap(ReportPreviewRenderer.renderLocationMapFigure(
            for: loc,
            scanTitle: "Grabung Schnitt 1",
            allowNetworkSnapshot: false
        ))
        XCTAssertEqual(fig.id, "gnss-map")
        XCTAssertEqual(fig.pixelWidth, 1080)
        XCTAssertEqual(fig.pixelHeight, 640)
        let renderedImage = try XCTUnwrap(UIImage(data: fig.pngData))
        XCTAssertEqual(Int(renderedImage.size.width * renderedImage.scale), 1080)
        XCTAssertEqual(Int(renderedImage.size.height * renderedImage.scale), 640)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("GNSSMapTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pcMetaWithLoc = ScanMetadata(
            schemaVersion: 1, appVersion: "1.3.0", appBuild: "5", scanID: UUID(),
            title: "Stephansplatz Trench", startedAt: Date(), savedAt: Date(), pointCount: 50,
            acceptedSamples: 50, processedFrames: 5, activeSeconds: 2.0,
            settings: ScanSettings(), deviceModel: "iPad", systemVersion: "18.0",
            depthWidth: 256, depthHeight: 192, unit: "metre",
            coordinateSystem: "Local", arkitToExportRowMajor: [1,0,0,0, 0,0,-1,0, 0,1,0,0, 0,0,0,1],
            depthSource: "ARFrame.sceneDepth", confidenceMeaning: "0,1,2",
            pointSelection: "voxel", colorSource: "camera", sessionNote: "GNSS map test",
            location: loc
        )
        let pcScanWithLoc = SavedScan(directory: tempDir.appendingPathComponent("pc1", isDirectory: true), metadata: pcMetaWithLoc)
        let pcMetaWithoutLoc = ScanMetadata(
            schemaVersion: 1, appVersion: "1.3.0", appBuild: "5", scanID: UUID(),
            title: "No GNSS Scan", startedAt: Date(), savedAt: Date(), pointCount: 50,
            acceptedSamples: 50, processedFrames: 5, activeSeconds: 2.0,
            settings: ScanSettings(), deviceModel: "iPad", systemVersion: "18.0",
            depthWidth: 256, depthHeight: 192, unit: "metre",
            coordinateSystem: "Local", arkitToExportRowMajor: [1,0,0,0, 0,0,-1,0, 0,1,0,0, 0,0,0,1],
            depthSource: "ARFrame.sceneDepth", confidenceMeaning: "0,1,2",
            pointSelection: "voxel", colorSource: "camera", sessionNote: "No GNSS",
            location: nil
        )
        let pcScanWithoutLoc = SavedScan(directory: tempDir.appendingPathComponent("pc2", isDirectory: true), metadata: pcMetaWithoutLoc)

        let pcPDF = try ScanReport.pointCloud(pcScanWithLoc, format: .pdf)
        defer { try? FileManager.default.removeItem(at: pcPDF.deletingLastPathComponent()) }
        let pcPDFDoc = try XCTUnwrap(PDFDocument(url: pcPDF))
        XCTAssertTrue(pcPDFDoc.string?.contains("GNSS") == true)
        XCTAssertTrue(pcPDFDoc.string?.contains("48.208174") == true)

        let pcDOCX = try ScanReport.pointCloud(pcScanWithLoc, format: .docx)
        defer { try? FileManager.default.removeItem(at: pcDOCX.deletingLastPathComponent()) }
        let pcDOCXDir = tempDir.appendingPathComponent("pc_docx", isDirectory: true)
        try ZipArchive.extract(from: pcDOCX, to: pcDOCXDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pcDOCXDir.appendingPathComponent("word/media/figure_1.png").path))
        let pcDocXML = try String(contentsOf: pcDOCXDir.appendingPathComponent("word/document.xml"), encoding: .utf8)
        XCTAssertTrue(pcDocXML.contains("WGS84"))

        var gProjectWithLoc = project()
        gProjectWithLoc.location = loc
        var gProjectWithoutLoc = project()
        gProjectWithoutLoc.location = nil

        let gPDF = try ScanReport.gaussian(gProjectWithLoc, format: .pdf)
        defer { try? FileManager.default.removeItem(at: gPDF.deletingLastPathComponent()) }
        let gPDFDoc = try XCTUnwrap(PDFDocument(url: gPDF))
        XCTAssertTrue(gPDFDoc.string?.contains("48.208174") == true)

        let gDOCX = try ScanReport.gaussian(gProjectWithLoc, format: .docx)
        defer { try? FileManager.default.removeItem(at: gDOCX.deletingLastPathComponent()) }
        let gDOCXDir = tempDir.appendingPathComponent("gs_docx", isDirectory: true)
        try ZipArchive.extract(from: gDOCX, to: gDOCXDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: gDOCXDir.appendingPathComponent("word/media/figure_1.png").path))

        let mapItems = ArchiveMapItem.loadAllGeoreferenced(
            pointClouds: [pcScanWithLoc, pcScanWithoutLoc],
            gaussians: [gProjectWithLoc, gProjectWithoutLoc]
        )
        XCTAssertEqual(mapItems.count, 2)
        XCTAssertTrue(mapItems.contains(where: { $0.kind == .pointCloud && $0.title == "Stephansplatz Trench" }))
        XCTAssertTrue(mapItems.contains(where: { $0.kind == .gaussian && $0.location == loc }))
        XCTAssertFalse(mapItems.contains(where: { $0.title == "No GNSS Scan" }))
    }

    func testPointCloudImageSavingAndSeparateZIPExport() throws {
        let scanID = UUID()
        var savedDirectory: URL?
        defer {
            ScanStorage.cleanupStagingImages(for: scanID)
            if let savedDirectory {
                try? FileManager.default.removeItem(at: savedDirectory)
            }
        }

        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            48,
            kCVPixelFormatType_32BGRA,
            nil,
            &pixelBuffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let pb = try XCTUnwrap(pixelBuffer)

        let ciContext = CIContext(options: [.cacheIntermediates: false])
        XCTAssertTrue(try ScanStorage.writeStagingImage(pb, index: 0, scanID: scanID, context: ciContext))
        XCTAssertTrue(try ScanStorage.writeStagingImage(pb, index: 1, scanID: scanID, context: ciContext))

        let stagingURL = try ScanStorage.stagingImagesDirectory(for: scanID)
        var settings = ScanSettings()
        settings.saveImages = true

        guard let cloud = pc_create(settings.core) else {
            XCTFail("pc_create returned nil")
            return
        }
        defer { pc_destroy(cloud) }

        let depth: [Float] = [1.0, 1.0, 1.0, 1.0]
        let confidence: [UInt8] = [2, 2, 2, 2]
        let luma: [UInt8] = [128, 128, 128, 128]
        let chroma: [UInt8] = [128, 128]
        let identity: [Float] = [
            1, 0, 0, 0,
            0, 1, 0, 0,
            0, 0, 1, 0,
            0, 0, 0, 1
        ]
        let ingested: Int32 = depth.withUnsafeBytes { depthPtr in
            confidence.withUnsafeBufferPointer { confPtr in
                luma.withUnsafeBufferPointer { lumaPtr in
                    chroma.withUnsafeBufferPointer { chromaPtr in
                        identity.withUnsafeBufferPointer { matPtr in
                            let pcFrame = PCFrame(
                                depth: depthPtr.baseAddress,
                                depthRowBytes: 2 * MemoryLayout<Float>.stride,
                                width: 2,
                                height: 2,
                                confidence: confPtr.baseAddress,
                                confidenceRowBytes: 2,
                                luma: lumaPtr.baseAddress,
                                chroma: chromaPtr.baseAddress,
                                lumaRowBytes: 2,
                                chromaRowBytes: 2,
                                imageWidth: 2,
                                imageHeight: 2,
                                chromaWidth: 1,
                                chromaHeight: 1,
                                videoRange: 0,
                                matrix709: 0,
                                fx: 100,
                                fy: 100,
                                cx: 1,
                                cy: 1,
                                cameraToWorld: matPtr.baseAddress
                            )
                            return pc_ingest(cloud, pcFrame)
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(ingested, 0)

        let stats = pc_stats(cloud)
        let metadata = ScanMetadata(
            schemaVersion: 1,
            appVersion: "1.2.0",
            appBuild: "4",
            scanID: scanID,
            title: "Scan With Images",
            startedAt: Date(timeIntervalSince1970: 1_790_000_000),
            savedAt: Date(timeIntervalSince1970: 1_790_000_004),
            pointCount: Int(stats.pointCount),
            acceptedSamples: stats.acceptedSamples,
            processedFrames: 1,
            activeSeconds: 4.0,
            settings: settings,
            deviceModel: "iPhone",
            systemVersion: "18.0",
            depthWidth: 2,
            depthHeight: 2,
            unit: "metre",
            coordinateSystem: "Local",
            arkitToExportRowMajor: [1,0,0,0, 0,0,-1,0, 0,1,0,0, 0,0,0,1],
            depthSource: "ARFrame.sceneDepth",
            confidenceMeaning: "0,1,2",
            pointSelection: "voxel",
            colorSource: "camera",
            sessionNote: "",
            savedImageCount: 2
        )

        let saved = try ScanStorage.save(
            cloud,
            metadata: metadata,
            format: .binaryPLY,
            stagingImagesURL: stagingURL
        )
        savedDirectory = saved.directory

        XCTAssertTrue(saved.hasImages)
        XCTAssertEqual(saved.imageCount, 2)
        XCTAssertEqual(saved.metadata.savedImageCount, 2)
        XCTAssertEqual(saved.imageURLs.map { $0.lastPathComponent }, ["frame_000000.jpg", "frame_000001.jpg"])

        let zipURL = try ScanStorage.exportImagesZIP(for: saved)
        defer { try? FileManager.default.removeItem(at: zipURL.deletingLastPathComponent()) }
        XCTAssertEqual(zipURL.lastPathComponent, "Images-\(scanID.uuidString.prefix(8)).zip")

        let extractDir = FileManager.default.temporaryDirectory.appendingPathComponent("extract-pc-images-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: extractDir) }
        try ZipArchive.extract(from: zipURL, to: extractDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: extractDir.appendingPathComponent("images/frame_000000.jpg").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: extractDir.appendingPathComponent("images/frame_000001.jpg").path))
    }

    func testGaussianSeparateImagesZIPExport() throws {
        let store = try GaussianStore(project: project())
        defer { try? FileManager.default.removeItem(at: store.directory) }

        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            48,
            kCVPixelFormatType_32BGRA,
            nil,
            &pixelBuffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let pb = try XCTUnwrap(pixelBuffer)

        let ciContext = CIContext(options: [.cacheIntermediates: false])
        let jpegBytes = try XCTUnwrap(ciContext.jpegRepresentation(
            of: CIImage(cvPixelBuffer: pb),
            colorSpace: CGColorSpaceCreateDeviceRGB(),
            options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92]
        ))

        let hash = GaussianStore.hash(jpegBytes)
        let imagesDir = store.directory.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        try jpegBytes.write(to: imagesDir.appendingPathComponent("frame_000000.jpg"), options: .atomic)
        try jpegBytes.write(to: imagesDir.appendingPathComponent("frame_000001.jpg"), options: .atomic)

        store.project.frames = [
            GaussianFrame(
                file_path: "images/frame_000000.jpg", w: 64, h: 48,
                fl_x: 100, fl_y: 100, cx: 32, cy: 24,
                transform_matrix: [[1,0,0,0],[0,1,0,0],[0,0,1,0],[0,0,0,1]],
                timestamp: 1.0, savedAt: Date(timeIntervalSince1970: 1_790_000_000), sha256: hash
            ),
            GaussianFrame(
                file_path: "images/frame_000001.jpg", w: 64, h: 48,
                fl_x: 100, fl_y: 100, cx: 32, cy: 24,
                transform_matrix: [[1,0,0,1],[0,1,0,0],[0,0,1,0],[0,0,0,1]],
                timestamp: 2.0, savedAt: Date(timeIntervalSince1970: 1_790_000_001), sha256: hash
            )
        ]
        try store.saveDataset()

        let zipURL = try store.exportImages()
        defer { try? FileManager.default.removeItem(at: zipURL.deletingLastPathComponent()) }
        XCTAssertEqual(zipURL.lastPathComponent, "Images-\(store.project.id.uuidString.prefix(8)).zip")

        let extractDir = FileManager.default.temporaryDirectory.appendingPathComponent("extract-gs-images-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: extractDir) }
        try ZipArchive.extract(from: zipURL, to: extractDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: extractDir.appendingPathComponent("images/frame_000000.jpg").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: extractDir.appendingPathComponent("images/frame_000001.jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: extractDir.appendingPathComponent("transforms.json").path))
    }

    func testProjectCollectionsAndTagsPersistenceAndThumbnails() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("OrgTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. ProjectCollectionStore CRUD + tag normalization + reload
        let storeURL = tempDir.appendingPathComponent("collections.json")
        let collectionStore = ProjectCollectionStore(storageURL: storeURL)
        let savedCollection = collectionStore.save(ProjectCollection(
            title: "Kampagne 2026",
            summary: "Schnitt 4 und Nordprofil im Bereich B",
            tags: ["#Excavation", "excavation", "Schnitt 4", "  "]
        ))
        XCTAssertEqual(savedCollection.title, "Kampagne 2026")
        XCTAssertEqual(savedCollection.summary, "Schnitt 4 und Nordprofil im Bereich B")
        XCTAssertEqual(savedCollection.tags, ["Excavation", "Schnitt 4"])

        let reloadedStore = ProjectCollectionStore(storageURL: storeURL)
        let reloaded = try XCTUnwrap(reloadedStore.collection(for: savedCollection.id))
        XCTAssertEqual(reloaded.summary, "Schnitt 4 und Nordprofil im Bereich B")
        XCTAssertEqual(reloaded.tags, ["Excavation", "Schnitt 4"])

        reloadedStore.delete(reloaded)
        XCTAssertTrue(reloadedStore.collections.isEmpty)

        // Register temporarily in shared store so report builders resolve the collection name
        let sharedCollection = ProjectCollectionStore.shared.save(ProjectCollection(
            title: "Forum Sektor B",
            summary: "Dokumentation Südwall",
            tags: ["Architektur"]
        ))
        defer { ProjectCollectionStore.shared.delete(sharedCollection) }

        // 2. Point Cloud organization + preview.png + PDF report
        let pcDir = tempDir.appendingPathComponent("pc-org", isDirectory: true)
        try FileManager.default.createDirectory(at: pcDir, withIntermediateDirectories: true)
        let asciiPLY = """
        ply
        format ascii 1.0
        element vertex 3
        property float x
        property float y
        property float z
        property uchar red
        property uchar green
        property uchar blue
        end_header
        0.0 0.0 0.0 210 120 60
        1.0 0.0 0.2 120 210 80
        0.4 0.9 0.5 80 140 220
        """
        try asciiPLY.write(to: pcDir.appendingPathComponent(ExportFormat.asciiPLY.fileName), atomically: true, encoding: .utf8)

        let pcMeta = ScanMetadata(
            schemaVersion: 1, appVersion: "1.3.0", appBuild: "5", scanID: UUID(),
            title: "Original Scan", startedAt: Date(), savedAt: Date(), pointCount: 3,
            acceptedSamples: 3, processedFrames: 1, activeSeconds: 1.0,
            settings: ScanSettings(), deviceModel: "iPad", systemVersion: "18.0",
            depthWidth: 256, depthHeight: 192, unit: "metre",
            coordinateSystem: "Local", arkitToExportRowMajor: [1,0,0,0, 0,0,-1,0, 0,1,0,0, 0,0,0,1],
            depthSource: "ARFrame.sceneDepth", confidenceMeaning: "0,1,2",
            pointSelection: "voxel", colorSource: "camera", sessionNote: "Org test"
        )
        let initialScan = SavedScan(directory: pcDir, metadata: pcMeta)
        let updatedScan = try ScanStorage.updateProjectOrganization(
            for: initialScan,
            title: "Befund 104 Nordprofil",
            projectDescription: "Kollapsbereich aus Mauerstein mit Mörtelresten",
            tags: ["#Befund", "Nordprofil", "befund"],
            collectionIDs: [sharedCollection.id, sharedCollection.id]
        )
        XCTAssertEqual(updatedScan.metadata.title, "Befund 104 Nordprofil")
        XCTAssertEqual(updatedScan.metadata.projectDescription, "Kollapsbereich aus Mauerstein mit Mörtelresten")
        XCTAssertEqual(updatedScan.metadata.tags, ["Befund", "Nordprofil"])
        XCTAssertEqual(updatedScan.metadata.collectionIDs, [sharedCollection.id])

        let decodedMeta = try JSONDecoder.iso8601Decoder.decode(
            ScanMetadata.self,
            from: Data(contentsOf: updatedScan.metadataURL)
        )
        XCTAssertEqual(decodedMeta.title, "Befund 104 Nordprofil")
        XCTAssertEqual(decodedMeta.projectDescription, "Kollapsbereich aus Mauerstein mit Mörtelresten")
        XCTAssertEqual(decodedMeta.collectionIDs, [sharedCollection.id])

        let pcThumb = ReportPreviewRenderer.pointCloudThumbnailImage(for: updatedScan)
        XCTAssertNotNil(pcThumb)
        XCTAssertTrue(FileManager.default.fileExists(atPath: updatedScan.previewImageURL.path))

        let pcReport = try ScanReport.pointCloud(updatedScan, format: .pdf)
        defer { try? FileManager.default.removeItem(at: pcReport.deletingLastPathComponent()) }
        let pcPDF = try XCTUnwrap(PDFDocument(url: pcReport))
        let pcText = pcPDF.string ?? ""
        XCTAssertTrue(pcText.contains("Befund 104 Nordprofil"))
        XCTAssertTrue(pcText.contains("Kollapsbereich"))
        XCTAssertTrue(pcText.contains("#Befund"))
        XCTAssertTrue(pcText.contains("Forum Sektor B"))

        // 3. Gaussian project organization + keyframe preview.png + PDF report
        var gProj = project()
        let gStore = try GaussianStore(project: gProj)
        defer { try? FileManager.default.removeItem(at: gStore.directory) }

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 48))
        let syntheticPhoto = renderer.image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        }
        let imgRel = "images/frame_000000.jpg"
        let imgURL = gStore.directory.appendingPathComponent(imgRel)
        try XCTUnwrap(syntheticPhoto.jpegData(compressionQuality: 0.9)).write(to: imgURL, options: .atomic)
        let imgHash = try GaussianStore.hashFile(imgURL)
        gStore.project.frames = [
            GaussianFrame(
                file_path: imgRel, w: 64, h: 48,
                fl_x: 100, fl_y: 100, cx: 32, cy: 24,
                transform_matrix: [[1,0,0,0], [0,1,0,0], [0,0,1,0], [0,0,0,1]],
                timestamp: 0.5, savedAt: Date(), sha256: imgHash
            )
        ]
        try gStore.saveDataset()
        gProj = gStore.project

        let updatedGaussian = try GaussianStore.updateProjectOrganization(
            for: gProj,
            title: "Mausoleum Kuppel Splat",
            projectDescription: "3D-Gaussian-Rekonstruktion des Innenraums",
            tags: ["Architektur", "#Kuppel"],
            collectionIDs: [sharedCollection.id]
        )
        XCTAssertEqual(updatedGaussian.title, "Mausoleum Kuppel Splat")
        XCTAssertEqual(updatedGaussian.projectDescription, "3D-Gaussian-Rekonstruktion des Innenraums")
        XCTAssertEqual(updatedGaussian.tags, ["Architektur", "Kuppel"])
        XCTAssertEqual(updatedGaussian.collectionIDs, [sharedCollection.id])

        let gThumb = ReportPreviewRenderer.gaussianThumbnailImage(for: updatedGaussian)
        XCTAssertNotNil(gThumb)
        XCTAssertTrue(FileManager.default.fileExists(atPath: updatedGaussian.previewImageURL.path))

        let gReport = try ScanReport.gaussian(updatedGaussian, format: .pdf)
        defer { try? FileManager.default.removeItem(at: gReport.deletingLastPathComponent()) }
        let gPDF = try XCTUnwrap(PDFDocument(url: gReport))
        let gText = gPDF.string ?? ""
        XCTAssertTrue(gText.contains("Mausoleum Kuppel Splat"))
        XCTAssertTrue(gText.contains("Innenraums"))
        XCTAssertTrue(gText.contains("#Kuppel"))
        XCTAssertTrue(gText.contains("Forum Sektor B"))
    }

    func testPhotoCoverageTrackerLevelsDeduplicationAndReset() {
        let tracker = PhotoCoverageTracker(voxelSize: 0.1)
        let targetPoint = SIMD3<Float>(0.05, 0.05, 0.05)

        // Single photo with duplicate points in the same voxel counts once -> singleView
        let snap1 = tracker.recordPhoto(
            worldPoints: [targetPoint, SIMD3<Float>(0.06, 0.05, 0.05), SIMD3<Float>(0.55, 0.05, 0.05)],
            cameraPosition: SIMD3<Float>(1.0, 0.05, 0.05)
        )
        XCTAssertEqual(snap1.stats.photoCount, 1)
        XCTAssertEqual(snap1.stats.coveredVoxelCount, 2)
        XCTAssertEqual(snap1.level(at: targetPoint), .singleView)
        XCTAssertEqual(snap1.level(at: SIMD3<Float>(2.0, 0.0, 0.0)), .uncovered)

        // Second photo from the SAME angle stays singleView (needs >=3 shots or >=2 distinct angles)
        let snap2 = tracker.recordPhoto(
            worldPoints: [targetPoint],
            cameraPosition: SIMD3<Float>(1.2, 0.05, 0.05)
        )
        XCTAssertEqual(snap2.stats.photoCount, 2)
        XCTAssertEqual(snap2.level(at: targetPoint), .singleView)

        // Third photo from a distinct viewing direction promotes to wellCovered
        let snap3 = tracker.recordPhoto(
            worldPoints: [targetPoint],
            cameraPosition: SIMD3<Float>(0.05, 0.05, 1.0)
        )
        XCTAssertEqual(snap3.stats.photoCount, 3)
        XCTAssertEqual(snap3.level(at: targetPoint), .wellCovered)
        XCTAssertEqual(snap3.stats.wellCoveredVoxelCount, 1)

        // Two distinct angles directly promote on second shot for a fresh voxel
        let secondVoxel = SIMD3<Float>(1.05, 0.05, 0.05)
        _ = tracker.recordPhoto(worldPoints: [secondVoxel], cameraPosition: SIMD3<Float>(2.0, 0.05, 0.05))
        let snap4 = tracker.recordPhoto(worldPoints: [secondVoxel], cameraPosition: SIMD3<Float>(1.05, 0.05, 1.0))
        XCTAssertEqual(snap4.level(at: secondVoxel), .wellCovered)

        let cleared = tracker.reset()
        XCTAssertEqual(cleared.stats, .zero)
        XCTAssertEqual(cleared.level(at: targetPoint), .uncovered)
    }

    func testPhotogrammetryStorePreservesImagesAndExportsZIPs() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("photogrammetry-store-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        var project = PhotogrammetryProject(
            id: UUID(),
            startedAt: Date(),
            updatedAt: Date(),
            appVersion: "1.3.0",
            appBuild: "5",
            device: "iPhone16,1",
            operatingSystem: "18.0",
            captureMode: .area,
            phase: .captured,
            shotCount: 2,
            passCount: 1
        )
        try PhotogrammetryStore.createDirectories(for: project, baseRoot: tempRoot)

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 48))
        let image = renderer.image { ctx in
            UIColor.systemMint.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        }
        let imgData = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
        let img1 = project.imagesDirectory(in: tempRoot).appendingPathComponent("IMG_0001.jpg")
        let img2 = project.imagesDirectory(in: tempRoot).appendingPathComponent("IMG_0002.jpg")
        try imgData.write(to: img1, options: .atomic)
        try imgData.write(to: img2, options: .atomic)

        // Simulate checkpoint artifact + reconstructed USDZ model
        let checkpointMarker = project.checkpointsDirectory(in: tempRoot).appendingPathComponent("tmp.ckpt")
        try Data("ckpt".utf8).write(to: checkpointMarker, options: .atomic)
        try Data("usdz-placeholder".utf8).write(to: project.modelURL(in: tempRoot), options: .atomic)
        project.phase = .completed
        try PhotogrammetryStore.save(project, baseRoot: tempRoot)
        PhotogrammetryStore.writeThumbnail(for: project, baseRoot: tempRoot)

        // Cleaning checkpoints must strictly preserve images and model.usdz
        PhotogrammetryStore.cleanupCheckpoints(for: project, baseRoot: tempRoot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.checkpointsDirectory(in: tempRoot).path))
        XCTAssertEqual(project.imageURLs(in: tempRoot).count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: project.modelURL(in: tempRoot).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: project.previewImageURL(in: tempRoot).path))

        let listed = try PhotogrammetryStore.list(baseRoot: tempRoot)
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(listed.first?.captureMode, .area)
        XCTAssertEqual(listed.first?.phase, .completed)

        let imagesZIP = try PhotogrammetryStore.exportImages(for: project, baseRoot: tempRoot)
        defer { try? FileManager.default.removeItem(at: imagesZIP.deletingLastPathComponent()) }
        let extractedImages = tempRoot.appendingPathComponent("extracted-images", isDirectory: true)
        try ZipArchive.extract(from: imagesZIP, to: extractedImages)
        XCTAssertTrue(FileManager.default.fileExists(atPath: extractedImages.appendingPathComponent("images/IMG_0001.jpg").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: extractedImages.appendingPathComponent("images/IMG_0002.jpg").path))

        let captureZIP = try PhotogrammetryStore.exportCapture(for: project, baseRoot: tempRoot)
        defer { try? FileManager.default.removeItem(at: captureZIP.deletingLastPathComponent()) }
        let extractedCapture = tempRoot.appendingPathComponent("extracted-capture", isDirectory: true)
        try ZipArchive.extract(from: captureZIP, to: extractedCapture)
        XCTAssertTrue(FileManager.default.fileExists(atPath: extractedCapture.appendingPathComponent("Photogrammetry/scan.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: extractedCapture.appendingPathComponent("Photogrammetry/model.usdz").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: extractedCapture.appendingPathComponent("Photogrammetry/images/IMG_0001.jpg").path))

        try PhotogrammetryStore.delete(project, baseRoot: tempRoot)
        XCTAssertTrue(try PhotogrammetryStore.list(baseRoot: tempRoot).isEmpty)
    }

    func testScanSettingsDefaultsSaveImagesEnabled() {
        let settings = ScanSettings()
        XCTAssertTrue(settings.saveImages)
    }

    func testPhotogrammetryStoreReconcilesStaleReconstructingProjects() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("photogrammetry-reconcile-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 48))
        let image = renderer.image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        }
        let imgData = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))

        // 1. Stale reconstructing project WITH non-empty model.usdz -> heals to .completed and keeps images/
        var completedProj = PhotogrammetryProject(
            id: UUID(),
            startedAt: Date(),
            updatedAt: Date(),
            appVersion: "1.3.0",
            appBuild: "5",
            device: "iPhone19,7",
            operatingSystem: "26.0",
            captureMode: .object,
            phase: .reconstructing,
            shotCount: 1,
            passCount: 1
        )
        try PhotogrammetryStore.createDirectories(for: completedProj, baseRoot: tempRoot)
        try imgData.write(to: completedProj.imagesDirectory(in: tempRoot).appendingPathComponent("IMG_0001.jpg"), options: .atomic)
        try Data("usdz-model-bytes".utf8).write(to: completedProj.modelURL(in: tempRoot), options: .atomic)
        try PhotogrammetryStore.save(completedProj, baseRoot: tempRoot)

        // 2. Stale reconstructing project WITHOUT model.usdz -> heals to .captured
        var incompleteProj = PhotogrammetryProject(
            id: UUID(),
            startedAt: Date().addingTimeInterval(-60),
            updatedAt: Date(),
            appVersion: "1.3.0",
            appBuild: "5",
            device: "iPhone19,7",
            operatingSystem: "26.0",
            captureMode: .area,
            phase: .reconstructing,
            shotCount: 1,
            passCount: 1
        )
        try PhotogrammetryStore.createDirectories(for: incompleteProj, baseRoot: tempRoot)
        try imgData.write(to: incompleteProj.imagesDirectory(in: tempRoot).appendingPathComponent("IMG_0001.jpg"), options: .atomic)
        try PhotogrammetryStore.save(incompleteProj, baseRoot: tempRoot)

        // 3. Actively reconstructing project excluded via reconcilingStaleExcept -> remains .reconstructing
        var activeProj = PhotogrammetryProject(
            id: UUID(),
            startedAt: Date().addingTimeInterval(-120),
            updatedAt: Date(),
            appVersion: "1.3.0",
            appBuild: "5",
            device: "iPhone19,7",
            operatingSystem: "26.0",
            captureMode: .object,
            phase: .reconstructing,
            shotCount: 1,
            passCount: 1
        )
        try PhotogrammetryStore.createDirectories(for: activeProj, baseRoot: tempRoot)
        try PhotogrammetryStore.save(activeProj, baseRoot: tempRoot)

        let listed = try PhotogrammetryStore.list(baseRoot: tempRoot, reconcilingStaleExcept: activeProj.id)
        let byID = Dictionary(uniqueKeysWithValues: listed.map { ($0.id, $0) })

        XCTAssertEqual(byID[completedProj.id]?.phase, .completed)
        XCTAssertEqual(completedProj.imageURLs(in: tempRoot).count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: completedProj.previewImageURL(in: tempRoot).path))
        XCTAssertEqual(byID[incompleteProj.id]?.phase, .captured)
        XCTAssertEqual(byID[activeProj.id]?.phase, .reconstructing)
    }
}

private extension JSONDecoder {
    static var iso8601Decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
