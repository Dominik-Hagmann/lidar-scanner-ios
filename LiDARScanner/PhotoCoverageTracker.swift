import ARKit
import SceneKit
import SwiftUI
import simd

struct PhotoCoverageVoxelKey: Hashable, Sendable {
    let x: Int32
    let y: Int32
    let z: Int32
}

enum PhotoCoverageLevel: UInt8, Sendable {
    case uncovered = 0
    case singleView = 1
    case wellCovered = 2
}

struct PhotoCoverageStats: Equatable, Sendable {
    let photoCount: Int
    let coveredVoxelCount: Int
    let wellCoveredVoxelCount: Int
    let meshCoveredRatio: Double
    let meshWellCoveredRatio: Double

    static let zero = PhotoCoverageStats(
        photoCount: 0,
        coveredVoxelCount: 0,
        wellCoveredVoxelCount: 0,
        meshCoveredRatio: 0,
        meshWellCoveredRatio: 0
    )
}

struct PhotoCoverageSnapshot: Sendable {
    static let defaultVoxelSize: Float = 0.08

    static let empty = PhotoCoverageSnapshot(
        voxelSize: defaultVoxelSize,
        levels: [:],
        cameraPositions: [],
        stats: .zero,
        version: 0
    )

    let voxelSize: Float
    let levels: [PhotoCoverageVoxelKey: PhotoCoverageLevel]
    let cameraPositions: [SIMD3<Float>]
    let stats: PhotoCoverageStats
    let version: Int

    func level(at worldPoint: SIMD3<Float>) -> PhotoCoverageLevel {
        guard !levels.isEmpty else { return .uncovered }
        let key = PhotoCoverageTracker.voxelKey(for: worldPoint, voxelSize: voxelSize)
        return levels[key] ?? .uncovered
    }
}

final class PhotoCoverageTracker: @unchecked Sendable {
    private struct VoxelEntry {
        var shotCount: UInt8
        var angleMask: UInt16
    }

    let voxelSize: Float
    private let lock = NSLock()
    private var voxels: [PhotoCoverageVoxelKey: VoxelEntry] = [:]
    private var levels: [PhotoCoverageVoxelKey: PhotoCoverageLevel] = [:]
    private var cameraPositions: [SIMD3<Float>] = []
    private var wellCoveredCount = 0
    private var version = 0

    init(voxelSize: Float = PhotoCoverageSnapshot.defaultVoxelSize) {
        self.voxelSize = max(0.02, voxelSize)
    }

    static func voxelKey(for point: SIMD3<Float>, voxelSize: Float) -> PhotoCoverageVoxelKey {
        let inv = 1.0 / voxelSize
        return PhotoCoverageVoxelKey(
            x: Int32(floor(point.x * inv)),
            y: Int32(floor(point.y * inv)),
            z: Int32(floor(point.z * inv))
        )
    }

    @discardableResult
    func reset() -> PhotoCoverageSnapshot {
        lock.lock()
        defer { lock.unlock() }
        voxels.removeAll(keepingCapacity: false)
        levels.removeAll(keepingCapacity: false)
        cameraPositions.removeAll(keepingCapacity: false)
        wellCoveredCount = 0
        version = 0
        return PhotoCoverageSnapshot(
            voxelSize: voxelSize,
            levels: [:],
            cameraPositions: [],
            stats: .zero,
            version: 0
        )
    }

    @discardableResult
    func recordPhoto(worldPoints: [SIMD3<Float>], cameraPosition: SIMD3<Float>) -> PhotoCoverageSnapshot {
        lock.lock()
        defer { lock.unlock() }

        cameraPositions.append(cameraPosition)

        var seenInPhoto = Set<PhotoCoverageVoxelKey>()
        seenInPhoto.reserveCapacity(min(worldPoints.count, 1024))

        for point in worldPoints {
            guard point.x.isFinite, point.y.isFinite, point.z.isFinite,
                  abs(point.x) <= 100_000, abs(point.y) <= 100_000, abs(point.z) <= 100_000 else {
                continue
            }
            let key = Self.voxelKey(for: point, voxelSize: voxelSize)
            guard seenInPhoto.insert(key).inserted else { continue }

            let binMask = viewingDirectionBit(from: point, to: cameraPosition)
            var entry = voxels[key] ?? VoxelEntry(shotCount: 0, angleMask: 0)
            if entry.shotCount < UInt8.max {
                entry.shotCount &+= 1
            }
            entry.angleMask |= binMask
            voxels[key] = entry

            let previousLevel = levels[key] ?? .uncovered
            let nextLevel = coverageLevel(for: entry)
            if nextLevel != previousLevel {
                levels[key] = nextLevel
                if previousLevel != .wellCovered && nextLevel == .wellCovered {
                    wellCoveredCount += 1
                }
            }
        }

        version += 1
        let stats = PhotoCoverageStats(
            photoCount: cameraPositions.count,
            coveredVoxelCount: levels.count,
            wellCoveredVoxelCount: wellCoveredCount,
            meshCoveredRatio: 0,
            meshWellCoveredRatio: 0
        )
        return PhotoCoverageSnapshot(
            voxelSize: voxelSize,
            levels: levels,
            cameraPositions: cameraPositions,
            stats: stats,
            version: version
        )
    }

    @discardableResult
    func recordPhoto(
        from frame: ARFrame,
        pixelStep: Int = 4,
        minDepth: Float = 0.2,
        maxDepth: Float = 4.5,
        minConfidence: UInt8 = 1
    ) -> PhotoCoverageSnapshot {
        guard let sceneDepth = frame.sceneDepth else {
            let transform = frame.camera.transform
            let camPos = SIMD3<Float>(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z)
            return recordPhoto(worldPoints: [], cameraPosition: camPos)
        }

        let depthBuffer = sceneDepth.depthMap
        let confidenceBuffer = sceneDepth.confidenceMap
        let width = CVPixelBufferGetWidth(depthBuffer)
        let height = CVPixelBufferGetHeight(depthBuffer)
        let transform = frame.camera.transform
        let camPos = SIMD3<Float>(transform.columns.3.x, transform.columns.3.y, transform.columns.3.z)

        guard width > 0, height > 0,
              CVPixelBufferGetPixelFormatType(depthBuffer) == kCVPixelFormatType_DepthFloat32,
              CVPixelBufferLockBaseAddress(depthBuffer, .readOnly) == kCVReturnSuccess else {
            return recordPhoto(worldPoints: [], cameraPosition: camPos)
        }
        defer { CVPixelBufferUnlockBaseAddress(depthBuffer, .readOnly) }

        var hasConfidence = false
        if let confidenceBuffer,
           CVPixelBufferGetPixelFormatType(confidenceBuffer) == kCVPixelFormatType_OneComponent8,
           CVPixelBufferGetWidth(confidenceBuffer) == width,
           CVPixelBufferGetHeight(confidenceBuffer) == height,
           CVPixelBufferLockBaseAddress(confidenceBuffer, .readOnly) == kCVReturnSuccess {
            hasConfidence = true
        }
        defer {
            if hasConfidence, let confidenceBuffer {
                CVPixelBufferUnlockBaseAddress(confidenceBuffer, .readOnly)
            }
        }

        guard let depthBase = CVPixelBufferGetBaseAddress(depthBuffer) else {
            return recordPhoto(worldPoints: [], cameraPosition: camPos)
        }
        let depthRowBytes = CVPixelBufferGetBytesPerRow(depthBuffer)
        let confBase = hasConfidence ? confidenceBuffer.flatMap { CVPixelBufferGetBaseAddress($0)?.assumingMemoryBound(to: UInt8.self) } : nil
        let confRowBytes = hasConfidence ? confidenceBuffer.map { CVPixelBufferGetBytesPerRow($0) } ?? 0 : 0

        let resolution = frame.camera.imageResolution
        guard resolution.width > 0, resolution.height > 0 else {
            return recordPhoto(worldPoints: [], cameraPosition: camPos)
        }
        let scaleX = Float(width) / Float(resolution.width)
        let scaleY = Float(height) / Float(resolution.height)
        let k = frame.camera.intrinsics
        let fx = k.columns.0.x * scaleX
        let fy = k.columns.1.y * scaleY
        let cx = k.columns.2.x * scaleX
        let cy = k.columns.2.y * scaleY
        guard fx > 0, fy > 0, fx.isFinite, fy.isFinite, cx.isFinite, cy.isFinite else {
            return recordPhoto(worldPoints: [], cameraPosition: camPos)
        }

        let step = max(1, pixelStep)
        var points: [SIMD3<Float>] = []
        points.reserveCapacity((width / step) * (height / step) / 2)

        for y in stride(from: 0, to: height, by: step) {
            let depthRow = depthBase.advanced(by: y * depthRowBytes).assumingMemoryBound(to: Float.self)
            let confRow = confBase?.advanced(by: y * confRowBytes)
            for x in stride(from: 0, to: width, by: step) {
                let d = depthRow[x]
                guard d.isFinite, d >= minDepth, d <= maxDepth else { continue }
                if let confRow {
                    let c = confRow[x]
                    if c > 2 || c < minConfidence { continue }
                }
                let a = (Float(x) - cx) * d / fx
                let b = -(Float(y) - cy) * d / fy
                let z = -d
                let world = simd_mul(transform, SIMD4<Float>(a, b, z, 1.0))
                points.append(SIMD3<Float>(world.x, world.y, world.z))
            }
        }

        return recordPhoto(worldPoints: points, cameraPosition: camPos)
    }

    static func computeMeshCoverageRatios(
        anchors: [ARMeshAnchor],
        snapshot: PhotoCoverageSnapshot
    ) -> (covered: Double, wellCovered: Double) {
        guard !anchors.isEmpty, !snapshot.levels.isEmpty else { return (0, 0) }
        let totalVertices = anchors.reduce(0) { $0 + $1.geometry.vertices.count }
        guard totalVertices > 0 else { return (0, 0) }

        let sampleStride = max(1, totalVertices / 4000)
        var sampled = 0
        var covered = 0
        var wellCovered = 0

        for anchor in anchors {
            let verts = anchor.geometry.vertices
            let count = verts.count
            guard count > 0 else { continue }
            let ptr = verts.buffer.contents().advanced(by: verts.offset)
            let strideBytes = verts.stride
            let transform = anchor.transform

            for i in stride(from: 0, to: count, by: sampleStride) {
                let local = ptr.advanced(by: i * strideBytes).assumingMemoryBound(to: SIMD3<Float>.self).pointee
                let world4 = simd_mul(transform, SIMD4<Float>(local.x, local.y, local.z, 1.0))
                let level = snapshot.level(at: SIMD3<Float>(world4.x, world4.y, world4.z))
                sampled += 1
                if level != .uncovered {
                    covered += 1
                    if level == .wellCovered {
                        wellCovered += 1
                    }
                }
            }
        }

        guard sampled > 0 else { return (0, 0) }
        return (Double(covered) / Double(sampled), Double(wellCovered) / Double(sampled))
    }

    private func viewingDirectionBit(from worldPoint: SIMD3<Float>, to cameraPosition: SIMD3<Float>) -> UInt16 {
        let delta = cameraPosition - worldPoint
        let len = simd_length(delta)
        guard len > 1e-4 else { return 1 }
        let dir = delta / len
        // 8 azimuth sectors × 2 elevation bands = 16 directional bins.
        let azimuth = atan2(dir.z, dir.x) // [-pi, pi]
        let normalizedAzimuth = (azimuth + .pi) / (2 * .pi)
        let sector = min(7, max(0, Int(floor(normalizedAzimuth * 8.0))))
        let elevBand = dir.y >= 0.35 ? 1 : 0
        let bin = elevBand * 8 + sector
        return UInt16(1) << bin
    }

    private func coverageLevel(for entry: VoxelEntry) -> PhotoCoverageLevel {
        if entry.shotCount == 0 {
            return .uncovered
        }
        if entry.shotCount >= 3 || (entry.shotCount >= 2 && entry.angleMask.nonzeroBitCount >= 2) {
            return .wellCovered
        }
        return .singleView
    }
}

enum PhotoCoverageVisuals {
    static func makeCoverageGeometry(from anchor: ARMeshAnchor, snapshot: PhotoCoverageSnapshot) -> SCNGeometry? {
        let geometry = anchor.geometry
        let verts = geometry.vertices
        let faces = geometry.faces
        guard verts.count > 0, faces.count > 0, faces.primitiveType == .triangle else { return nil }

        let vPtr = verts.buffer.contents().advanced(by: verts.offset)
        let vStride = verts.stride
        let transform = anchor.transform

        var flatVertices = [Float]()
        flatVertices.reserveCapacity(verts.count * 3)
        var flatColors = [Float]()
        flatColors.reserveCapacity(verts.count * 4)

        for i in 0..<verts.count {
            let local = vPtr.advanced(by: i * vStride).assumingMemoryBound(to: SIMD3<Float>.self).pointee
            flatVertices.append(local.x)
            flatVertices.append(local.y)
            flatVertices.append(local.z)

            let world4 = simd_mul(transform, SIMD4<Float>(local.x, local.y, local.z, 1.0))
            let level = snapshot.level(at: SIMD3<Float>(world4.x, world4.y, world4.z))
            switch level {
            case .uncovered:
                flatColors.append(contentsOf: [1.0, 0.42, 0.22, 0.16])
            case .singleView:
                flatColors.append(contentsOf: [1.0, 0.80, 0.16, 0.34])
            case .wellCovered:
                flatColors.append(contentsOf: [0.24, 0.92, 0.66, 0.38])
            }
        }

        let fPtr = faces.buffer.contents()
        let indexCount = faces.count * 3
        let indexData: Data
        if faces.bytesPerIndex == 2 {
            indexData = Data(bytes: fPtr, count: indexCount * MemoryLayout<UInt16>.size)
        } else {
            indexData = Data(bytes: fPtr, count: indexCount * MemoryLayout<UInt32>.size)
        }

        let vertexSource = SCNGeometrySource(
            data: flatVertices.withUnsafeBytes { Data($0) },
            semantic: .vertex,
            vectorCount: verts.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: 4,
            dataOffset: 0,
            dataStride: 12
        )
        let colorSource = SCNGeometrySource(
            data: flatColors.withUnsafeBytes { Data($0) },
            semantic: .color,
            vectorCount: verts.count,
            usesFloatComponents: true,
            componentsPerVector: 4,
            bytesPerComponent: 4,
            dataOffset: 0,
            dataStride: 16
        )
        let element = SCNGeometryElement(
            data: indexData,
            primitiveType: .triangles,
            primitiveCount: faces.count,
            bytesPerIndex: faces.bytesPerIndex
        )

        let scn = SCNGeometry(sources: [vertexSource, colorSource], elements: [element])
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.fillMode = .fill
        mat.diffuse.contents = UIColor.white
        mat.isDoubleSided = true
        mat.writesToDepthBuffer = false
        mat.blendMode = .alpha
        scn.materials = [mat]
        return scn
    }

    static func syncCameraPins(into rootNode: SCNNode, positions: [SIMD3<Float>], existingCount: inout Int) {
        if positions.count < existingCount {
            rootNode.childNodes.forEach { $0.removeFromParentNode() }
            existingCount = 0
        }
        guard positions.count > existingCount else { return }

        let sphere = SCNSphere(radius: 0.016)
        sphere.segmentCount = 10
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = UIColor(red: 0.38, green: 0.93, blue: 0.76, alpha: 0.85)
        material.writesToDepthBuffer = false
        sphere.materials = [material]

        for i in existingCount..<positions.count {
            let pin = SCNNode(geometry: sphere)
            pin.simdPosition = positions[i]
            rootNode.addChildNode(pin)
        }
        existingCount = positions.count
    }
}

struct PhotoCoverageLegendBar: View {
    let snapshot: PhotoCoverageSnapshot
    let meshCoveredRatio: Double
    @ObservedObject private var language = LanguageManager.shared

    var body: some View {
        HStack(spacing: 10) {
            legendDot(color: Color(red: 1.0, green: 0.42, blue: 0.22), label: L("Missing"))
            legendDot(color: Color(red: 1.0, green: 0.80, blue: 0.16), label: L("1 View"))
            legendDot(color: Color(red: 0.24, green: 0.92, blue: 0.66), label: L("Covered"))
            Spacer(minLength: 4)
            if meshCoveredRatio > 0 {
                Text("\(Int((meshCoveredRatio * 100).rounded()))%")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
            }
            Label("\(snapshot.stats.photoCount)", systemImage: "camera.fill")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private func legendDot(color: Color, label: String) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white.opacity(0.9))
        }
    }
}
