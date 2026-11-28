import ARKit
import CoreImage
import UIKit

/// Runs ARKit body tracking and streams each frame to the connected client:
/// one JSON text message (camera, body joints) followed by binary messages
/// (JPEG color image, LiDAR depth in millimeters, person segmentation).
final class SensorSession: NSObject, ARSessionDelegate {
    enum Kind: UInt8 { case jpeg = 1, depthMM = 2, segmentation = 3 }

    let session = ARSession()
    let server: BridgeServer
    var onStatus: ((String) -> Void)?
    var onFPS: ((Int, Bool) -> Void)?

    var jpegQuality: CGFloat = 0.6
    var maxImageWidth: CGFloat = 960

    private let ci = CIContext()
    private let encodeQueue = DispatchQueue(label: "bridge.encode")
    private let busyLock = NSLock()
    private var busy = false
    private var sent = 0
    private var t0 = CACurrentMediaTime()
    private var lastBody = false
    private(set) var semantics: [String] = []

    init(server: BridgeServer) {
        self.server = server
        super.init()
        session.delegate = self
        session.delegateQueue = DispatchQueue(label: "bridge.ar")
    }

    func start() {
        guard ARBodyTrackingConfiguration.isSupported else {
            onStatus?("Body tracking is not supported on this device")
            return
        }
        let config = ARBodyTrackingConfiguration()
        config.automaticSkeletonScaleEstimationEnabled = true
        // Ask for as many sensors as the device allows in this configuration.
        let wanted: [(ARConfiguration.FrameSemantics, String)] = [(.sceneDepth, "sceneDepth"), (.personSegmentationWithDepth, "personSegmentationWithDepth")]
        let all = wanted.reduce(into: ARConfiguration.FrameSemantics()) { $0.insert($1.0) }
        if ARBodyTrackingConfiguration.supportsFrameSemantics(all) {
            config.frameSemantics.formUnion(all)
            semantics = wanted.map(\.1)
        } else {
            for (s, name) in wanted where ARBodyTrackingConfiguration.supportsFrameSemantics(s) {
                config.frameSemantics.insert(s); semantics.append(name); break
            }
        }
        session.run(config)
        onStatus?("Running: " + (semantics.isEmpty ? "body tracking" : "body tracking + " + semantics.joined(separator: " + ")))
    }

    func helloMessage() -> Data {
        let hello: [String: Any] = [
            "type": "hello",
            "protocol": 1,
            "jointNames": ARSkeletonDefinition.defaultBody3D.jointNames,
            "semantics": semantics,
            "imageOrientation": "landscapeRight",
        ]
        return (try? JSONSerialization.data(withJSONObject: hello)) ?? Data()
    }

    // MARK: ARSessionDelegate

    func session(_ session: ARSession, didFailWithError error: Error) {
        onStatus?("AR error: \(error.localizedDescription)")
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard server.hasClient else { return }
        busyLock.lock()
        if busy { busyLock.unlock(); return }      // drop frames while the previous one is still being sent
        busy = true
        busyLock.unlock()

        let body = frame.anchors.compactMap { $0 as? ARBodyAnchor }.first
        let meta = metadata(frame, body)
        let pixel = frame.capturedImage
        let depth = frame.sceneDepth?.depthMap ?? frame.estimatedDepthData
        let seg = frame.segmentationBuffer
        let t = frame.timestamp
        let tracked = body?.isTracked ?? false

        encodeQueue.async { [weak self] in
            guard let self else { return }
            var messages: [(Data, Bool)] = [(meta, true)]
            if let jpeg = self.jpeg(pixel) { messages.append((self.packet(.jpeg, jpeg.1, jpeg.2, t, jpeg.0), false)) }
            if let depth, let d = Self.depthMillimeters(depth) { messages.append((self.packet(.depthMM, d.1, d.2, t, d.0), false)) }
            if let seg, let s = Self.bytes8(seg) { messages.append((self.packet(.segmentation, s.1, s.2, t, s.0), false)) }
            self.sendAll(messages[...]) {
                self.busyLock.lock(); self.busy = false; self.busyLock.unlock()
                self.countFrame(tracked)
            }
        }
    }

    // MARK: Encoding

    private func sendAll(_ list: ArraySlice<(Data, Bool)>, done: @escaping () -> Void) {
        guard let first = list.first else { done(); return }
        server.send(first.0, text: first.1) { [weak self] in self?.sendAll(list.dropFirst(), done: done) }
    }

    private func countFrame(_ tracked: Bool) {
        sent += 1
        let now = CACurrentMediaTime()
        if now - t0 >= 1 || tracked != lastBody {
            let fps = Int(Double(sent) / max(now - t0, 0.001))
            if now - t0 >= 1 { sent = 0; t0 = now }
            lastBody = tracked
            onFPS?(fps, tracked)
        }
    }

    /// Header (little-endian, 20 bytes): kind u8, 3 reserved bytes, width u32, height u32, timestamp f64.
    private func packet(_ kind: Kind, _ w: Int, _ h: Int, _ t: TimeInterval, _ payload: Data) -> Data {
        var d = Data(capacity: 20 + payload.count)
        d.append(kind.rawValue); d.append(contentsOf: [0, 0, 0])
        withUnsafeBytes(of: UInt32(w).littleEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(h).littleEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: t.bitPattern.littleEndian) { d.append(contentsOf: $0) }
        d.append(payload)
        return d
    }

    private func jpeg(_ pb: CVPixelBuffer) -> (Data, Int, Int)? {
        var img = CIImage(cvPixelBuffer: pb)
        let w = img.extent.width
        if w > maxImageWidth {
            let s = maxImageWidth / w
            img = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
        }
        let key = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let data = ci.jpegRepresentation(of: img, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [key: jpegQuality]) else { return nil }
        return (data, Int(img.extent.width.rounded()), Int(img.extent.height.rounded()))
    }

    /// Float32 meters → UInt16 millimeters (0 = no data).
    private static func depthMillimeters(_ pb: CVPixelBuffer) -> (Data, Int, Int)? {
        guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_DepthFloat32 else { return nil }
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        var out = [UInt16](repeating: 0, count: w * h)
        for y in 0..<h {
            let src = (base + y * row).assumingMemoryBound(to: Float32.self)
            for x in 0..<w {
                let m = src[x]
                out[y * w + x] = m.isFinite && m > 0 ? UInt16(min(m * 1000, 65535)).littleEndian : 0
            }
        }
        return (out.withUnsafeBufferPointer { Data(buffer: $0) }, w, h)
    }

    /// One byte per pixel (person segmentation: 0 = background, 255 = person).
    private static func bytes8(_ pb: CVPixelBuffer) -> (Data, Int, Int)? {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        var out = Data(capacity: w * h)
        for y in 0..<h { out.append(Data(bytes: base + y * row, count: w)) }
        return (out, w, h)
    }

    // MARK: Metadata

    private func metadata(_ frame: ARFrame, _ body: ARBodyAnchor?) -> Data {
        let cam = frame.camera
        let res = cam.imageResolution
        var m: [String: Any] = [
            "type": "frame",
            "t": frame.timestamp,
            "image": [Int(res.width), Int(res.height)],
            "intrinsics": Self.flat(cam.intrinsics),
            "cameraTransform": Self.flat(cam.transform),
            "tracking": Self.trackingName(cam.trackingState),
        ]
        if let body {
            let world = body.transform
            let toCamera = cam.transform.inverse
            let skel = body.skeleton
            var joints: [[Double]] = []
            joints.reserveCapacity(skel.jointModelTransforms.count)
            for (i, model) in skel.jointModelTransforms.enumerated() {
                let w = world * model
                let p = simd_make_float3(w.columns.3)
                let c = toCamera * w.columns.3
                let uv = cam.projectPoint(p, orientation: .landscapeRight, viewportSize: res)
                // camera space (meters, x right, y up, -z forward), then pixel coords in the full-resolution image
                joints.append([Self.r(c.x), Self.r(c.y), Self.r(c.z), Self.r(Float(uv.x)), Self.r(Float(uv.y)), skel.isJointTracked(i) ? 1 : 0])
            }
            m["body"] = [
                "tracked": body.isTracked,
                "scale": Double(body.estimatedScaleFactor),
                "root": Self.flat(world),
                "joints": joints,
            ]
        }
        return (try? JSONSerialization.data(withJSONObject: m)) ?? Data()
    }

    private static func r(_ v: Float) -> Double { (Double(v) * 10000).rounded() / 10000 }
    private static func flat(_ m: simd_float4x4) -> [Double] { [m.columns.0, m.columns.1, m.columns.2, m.columns.3].flatMap { [r($0.x), r($0.y), r($0.z), r($0.w)] } }
    private static func flat(_ m: simd_float3x3) -> [Double] { [m.columns.0, m.columns.1, m.columns.2].flatMap { [r($0.x), r($0.y), r($0.z)] } }

    private static func trackingName(_ s: ARCamera.TrackingState) -> String {
        switch s {
        case .normal: return "normal"
        case .notAvailable: return "notAvailable"
        case .limited: return "limited"
        }
    }
}
