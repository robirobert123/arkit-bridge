import ARKit
import CoreImage
import UIKit

/// Runs ARKit and streams each frame to the connected client:
/// one JSON text message (camera, body joints) followed by binary messages
/// (JPEG color image, LiDAR depth in millimeters, person segmentation).
/// Two modes, because ARKit cannot give everything at once:
/// - `body`  (default): ARBodyTrackingConfiguration, 3D skeleton; on current iPhones no depth or segmentation.
/// - `lidar`: ARWorldTrackingConfiguration with LiDAR depth, person segmentation and the 2D body skeleton.
final class SensorSession: NSObject, ARSessionDelegate {
    enum Kind: UInt8 { case jpeg = 1, depthMM = 2, segmentation = 3 }
    enum Mode: String, CaseIterable { case body, lidar }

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
    private var busySince = 0.0
    private var sent = 0
    private var t0 = CACurrentMediaTime()
    private var lastBody = false
    private(set) var semantics: [String] = []
    private(set) var mode: Mode = .body

    init(server: BridgeServer) {
        self.server = server
        super.init()
        session.delegate = self
        session.delegateQueue = DispatchQueue(label: "bridge.ar")
    }

    func start() { setMode(.body) }

    /// Switches the ARKit configuration; the client gets a new hello saying what is available now.
    func setMode(_ m: Mode) {
        var found: [String] = []
        let config: ARConfiguration
        switch m {
        case .body:
            guard ARBodyTrackingConfiguration.isSupported else { onStatus?("Body tracking is not supported on this device"); return }
            let c = ARBodyTrackingConfiguration()
            c.automaticSkeletonScaleEstimationEnabled = true
            Self.addSupported([(.sceneDepth, "sceneDepth"), (.personSegmentationWithDepth, "personSegmentationWithDepth")],
                              to: c, supports: ARBodyTrackingConfiguration.supportsFrameSemantics, names: &found)
            config = c
        case .lidar:
            let c = ARWorldTrackingConfiguration()
            Self.addSupported([(.sceneDepth, "sceneDepth"), (.smoothedSceneDepth, "smoothedSceneDepth"),
                               (.personSegmentationWithDepth, "personSegmentationWithDepth"), (.bodyDetection, "bodyDetection")],
                              to: c, supports: ARWorldTrackingConfiguration.supportsFrameSemantics, names: &found)
            config = c
        }
        mode = m
        semantics = found
        session.run(config, options: [.resetTracking, .removeExistingAnchors])
        onStatus?("Mode \(m.rawValue): " + (found.isEmpty ? "camera only" : found.joined(separator: " + ")))
    }

    /// Adds each wanted frame semantic only if the device supports it together with the ones already added.
    private static func addSupported(_ wanted: [(ARConfiguration.FrameSemantics, String)], to c: ARConfiguration,
                                     supports: (ARConfiguration.FrameSemantics) -> Bool, names: inout [String]) {
        for (s, name) in wanted where supports(c.frameSemantics.union(s)) {
            c.frameSemantics.insert(s); names.append(name)
        }
    }

    /// {"type":"mode","mode":"lidar"|"body"} from the computer.
    func handleCommand(_ data: Data) -> Bool {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              j["type"] as? String == "mode", let name = j["mode"] as? String, let m = Mode(rawValue: name) else { return false }
        DispatchQueue.main.async { self.setMode(m) }
        return true
    }

    func helloMessage() -> Data {
        let hello: [String: Any] = [
            "type": "hello",
            "protocol": 1,
            "mode": mode.rawValue,
            "modes": Mode.allCases.map(\.rawValue),
            "jointNames": ARSkeletonDefinition.defaultBody3D.jointNames,
            "jointNames2D": ARSkeletonDefinition.defaultBody2D.jointNames,
            "semantics": semantics,
            "imageOrientation": "landscapeRight",
        ]
        return (try? JSONSerialization.data(withJSONObject: hello)) ?? Data()
    }

    // MARK: ARSessionDelegate

    func session(_ session: ARSession, didFailWithError error: Error) {
        onStatus?("AR error: \(error.localizedDescription)")
    }

    // Stall watchdog: with a client connected, frames must keep going out. If none went out for 3 s while ARKit
    // keeps delivering, drop the client (it reconnects); if ARKit itself stopped for 3 s, restart the configuration.
    private var lastSent = CACurrentMediaTime()
    private var lastFrame = CACurrentMediaTime()
    private lazy var watchdog: DispatchSourceTimer = {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "bridge.watchdog"))
        t.schedule(deadline: .now() + 3, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self, self.server.hasClient else { return }
            let now = CACurrentMediaTime()
            if now - self.lastFrame > 3 {
                self.lastFrame = now
                DispatchQueue.main.async { self.setMode(self.mode) }
            } else if now - self.lastSent > 3 {
                self.lastSent = now
                self.busyLock.lock(); self.busy = false; self.busyLock.unlock()
                self.server.dropClient()
            }
        }
        return t
    }()
    private var watchdogStarted = false

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        lastFrame = CACurrentMediaTime()
        if !watchdogStarted { watchdogStarted = true; watchdog.resume() }
        guard server.hasClient else { lastSent = lastFrame; return }
        busyLock.lock()
        // Drop frames while the previous one is still being sent. If a send never completes (the computer went away
        // mid-send), give up on it after 1 s instead of staying silent forever.
        if busy && CACurrentMediaTime() - busySince < 1 { busyLock.unlock(); return }
        busy = true
        busySince = CACurrentMediaTime()
        busyLock.unlock()

        let body = frame.anchors.compactMap { $0 as? ARBodyAnchor }.first
        let meta = metadata(frame, body, frame.detectedBody)
        let pixel = frame.capturedImage
        let depth = frame.smoothedSceneDepth?.depthMap ?? frame.sceneDepth?.depthMap ?? frame.estimatedDepthData
        let seg = frame.segmentationBuffer
        let t = frame.timestamp
        let tracked = body?.isTracked ?? (frame.detectedBody != nil)

        encodeQueue.async { [weak self] in
            guard let self else { return }
            var messages: [(Data, Bool)] = [(meta, true)]
            if let jpeg = self.jpeg(pixel) { messages.append((self.packet(.jpeg, jpeg.1, jpeg.2, t, jpeg.0), false)) }
            if let depth, let d = Self.depthMillimeters(depth) { messages.append((self.packet(.depthMM, d.1, d.2, t, d.0), false)) }
            if let seg, let s = Self.bytes8(seg) { messages.append((self.packet(.segmentation, s.1, s.2, t, s.0), false)) }
            self.sendAll(messages[...]) {
                self.busyLock.lock(); self.busy = false; self.busyLock.unlock()
                self.lastSent = CACurrentMediaTime()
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

    private func metadata(_ frame: ARFrame, _ body: ARBodyAnchor?, _ body2D: ARBody2D?) -> Data {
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
                // isJointTracked(i) is false for every joint on iOS 26 even while the body is tracked,
                // so the flag is 1 when either says so (the body flag is also sent separately).
                let ok = skel.isJointTracked(i) || body.isTracked
                joints.append([Self.r(c.x), Self.r(c.y), Self.r(c.z), Self.r(Float(uv.x)), Self.r(Float(uv.y)), ok ? 1 : 0])
            }
            m["body"] = [
                "tracked": body.isTracked,
                "scale": Self.r(Float(body.estimatedScaleFactor)),
                "root": Self.flat(world),
                "joints": joints,
            ]
        }
        if let body2D {
            // 2D skeleton (lidar mode): pixel coords in the full-resolution landscapeRight image, as for the 3D joints.
            let sk = body2D.skeleton
            m["body2D"] = [
                // Joints ARKit cannot see come as NaN: sent as (-1, -1), not tracked.
                "joints": sk.jointLandmarks.enumerated().map { i, p -> [Double] in
                    guard p.x.isFinite, p.y.isFinite else { return [-1, -1, 0] }
                    return [Self.r(p.x * Float(res.width)), Self.r(p.y * Float(res.height)), sk.isJointTracked(i) ? 1 : 0]
                },
            ]
        }
        return (try? JSONSerialization.data(withJSONObject: m)) ?? Data()
    }

    // JSONSerialization raises an Objective-C exception (not catchable with try?) on NaN/Infinity, which aborts the
    // app; ARKit returns NaN for joints it cannot see. Non-finite values are sent as 0.
    private static func r(_ v: Float) -> Double { v.isFinite ? (Double(v) * 10000).rounded() / 10000 : 0 }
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
