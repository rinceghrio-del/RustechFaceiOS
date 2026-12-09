import Foundation
import AVFoundation
import Vision
import UIKit
import SwiftUI
#if canImport(TensorFlowLite)
import TensorFlowLite
#endif

// MARK: - Face observation

struct FaceObs {
    var box: CGRect            // normalized, top-left origin, upright image
    var leftEye: CGPoint?      // normalized, top-left origin
    var rightEye: CGPoint?
    var yawDeg: Float
    var rollDeg: Float
}

// MARK: - Face detection (Apple Vision)

enum FaceDetector {
    static func detect(_ pb: CVPixelBuffer) -> FaceObs? {
        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pb, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        guard let results = request.results, !results.isEmpty else { return nil }
        var best: VNFaceObservation? = nil
        for r in results {
            if best == nil || r.boundingBox.width > best!.boundingBox.width { best = r }
        }
        guard let obs = best else { return nil }
        let bb = obs.boundingBox
        let box = CGRect(x: bb.minX, y: 1 - bb.maxY, width: bb.width, height: bb.height)

        func center(_ region: VNFaceLandmarkRegion2D?) -> CGPoint? {
            guard let region = region, region.pointCount > 0 else { return nil }
            var sx: CGFloat = 0
            var sy: CGFloat = 0
            let pts = region.normalizedPoints
            for p in pts { sx += p.x; sy += p.y }
            let ax = sx / CGFloat(pts.count)
            let ay = sy / CGFloat(pts.count)
            return CGPoint(x: bb.minX + ax * bb.width, y: 1 - (bb.minY + ay * bb.height))
        }
        let le = center(obs.landmarks?.leftEye)
        let re = center(obs.landmarks?.rightEye)
        let yaw = (obs.yaw?.floatValue ?? 0) * 180 / Float.pi
        let roll = (obs.roll?.floatValue ?? 0) * 180 / Float.pi
        return FaceObs(box: box, leftEye: le, rightEye: re, yawDeg: yaw, rollDeg: roll)
    }
}

// MARK: - Alignment (112x112, pure Swift)

enum FaceAligner {
    static let size = 112
    private static let alignLeftX: Float = 38.2946
    private static let alignRightX: Float = 73.5318
    private static let alignEyeY: Float = 51.6

    /// RGB floats [112*112*3], normalized (x-127.5)/128, o nil kung hindi ma-align.
    static func alignedInput(pb: CVPixelBuffer, obs: FaceObs) -> [Float]? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let W = CVPixelBufferGetWidth(pb)
        let H = CVPixelBufferGetHeight(pb)
        let stride = CVPixelBufferGetBytesPerRow(pb)
        let ptr = base.assumingMemoryBound(to: UInt8.self)

        // Mga transform: output(u,v) -> source(x,y)
        var p1x: Float = 0, p1y: Float = 0
        var cosA: Float = 1, sinA: Float = 0
        var scale: Float = 1
        var useAlign = false

        if let le = obs.leftEye, let re = obs.rightEye {
            var a = CGPoint(x: le.x * CGFloat(W), y: le.y * CGFloat(H))
            var b = CGPoint(x: re.x * CGFloat(W), y: re.y * CGFloat(H))
            if a.x > b.x { swap(&a, &b) }
            let dx = Float(b.x - a.x)
            let dy = Float(b.y - a.y)
            let dist = (dx * dx + dy * dy).squareRoot()
            if dist >= 20 {
                p1x = Float(a.x)
                p1y = Float(a.y)
                let ang = atan2f(dy, dx)
                cosA = cosf(ang)
                sinA = sinf(ang)
                scale = (alignRightX - alignLeftX) / dist
                useAlign = true
            }
        }

        // Fallback: crop ng buong box
        let boxX = Float(obs.box.minX) * Float(W)
        let boxY = Float(obs.box.minY) * Float(H)
        let boxW = max(8, Float(obs.box.width) * Float(W))
        let boxH = max(8, Float(obs.box.height) * Float(H))

        var out = [Float](repeating: 0, count: size * size * 3)
        let fs = Float(size)

        for v in 0..<size {
            for u in 0..<size {
                var sx: Float
                var sy: Float
                if useAlign {
                    let ox = (Float(u) - alignLeftX) / scale
                    let oy = (Float(v) - alignEyeY) / scale
                    sx = p1x + cosA * ox - sinA * oy
                    sy = p1y + sinA * ox + cosA * oy
                } else {
                    sx = boxX + (Float(u) / fs) * boxW
                    sy = boxY + (Float(v) / fs) * boxH
                }
                let x0 = Int(floorf(sx))
                let y0 = Int(floorf(sy))
                var r: Float = 0, g: Float = 0, bl: Float = 0
                if x0 >= 0 && y0 >= 0 && x0 + 1 < W && y0 + 1 < H {
                    let ax = sx - Float(x0)
                    let ay = sy - Float(y0)
                    let i00 = y0 * stride + x0 * 4
                    let i10 = i00 + 4
                    let i01 = i00 + stride
                    let i11 = i01 + 4
                    func mix(_ c: Int) -> Float {
                        let top = Float(ptr[i00 + c]) * (1 - ax) + Float(ptr[i10 + c]) * ax
                        let bot = Float(ptr[i01 + c]) * (1 - ax) + Float(ptr[i11 + c]) * ax
                        return top * (1 - ay) + bot * ay
                    }
                    bl = mix(0)   // BGRA
                    g = mix(1)
                    r = mix(2)
                }
                let o = (v * size + u) * 3
                out[o] = (r - 127.5) / 128.0
                out[o + 1] = (g - 127.5) / 128.0
                out[o + 2] = (bl - 127.5) / 128.0
            }
        }
        return out
    }
}

// MARK: - Face embedder (TensorFlow Lite - MobileFaceNet)

final class FaceEmbedder {
    static let outputSize = 192

    #if canImport(TensorFlowLite)
    private var interpreter: Interpreter? = nil
    #endif
    private let lock = NSLock()
    private(set) var statusNote = ""

    var isReady: Bool {
        #if canImport(TensorFlowLite)
        return interpreter != nil
        #else
        return false
        #endif
    }

    init() {
        #if canImport(TensorFlowLite)
        if let path = Bundle.main.path(forResource: "face_embedder", ofType: "tflite") {
            do {
                var opts = Interpreter.Options()
                opts.threadCount = 2
                let it = try Interpreter(modelPath: path, options: opts)
                try it.allocateTensors()
                interpreter = it
                statusNote = "face model OK"
            } catch {
                statusNote = "face model error: \(error)"
            }
        } else {
            statusNote = "walang face_embedder.tflite"
        }
        #else
        statusNote = "TensorFlowLite wala sa build (walang face recognition)"
        #endif
    }

    func embed(_ input: [Float]) -> [Float]? {
        #if canImport(TensorFlowLite)
        lock.lock()
        defer { lock.unlock() }
        guard let it = interpreter else { return nil }
        do {
            let data = input.withUnsafeBufferPointer { Data(buffer: $0) }
            try it.copy(data, toInputAt: 0)
            try it.invoke()
            let out = try it.output(at: 0)
            let floats: [Float] = out.data.withUnsafeBytes { raw in
                Array(raw.bindMemory(to: Float.self))
            }
            if floats.isEmpty { return nil }
            var sumSq: Float = 0
            for v in floats { sumSq += v * v }
            let norm = max(sumSq.squareRoot(), 1e-6)
            return floats.map { $0 / norm }
        } catch {
            return nil
        }
        #else
        return nil
        #endif
    }
}

// MARK: - Camera

final class CameraService: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {

    let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "rustech.camera", qos: .userInitiated)
    private var configured = false
    private var lastRun: CFAbsoluteTime = 0
    private let minInterval: CFAbsoluteTime = 0.08

    /// Tinatawag sa camera queue, ~12fps.
    var onFrame: ((CVPixelBuffer) -> Void)?

    private let pendingLock = NSLock()
    private var pending: [(CVPixelBuffer) -> Void] = []

    /// Kunin ang susunod na frame (para sa litrato / vision).
    func captureNextFrame(_ cb: @escaping (CVPixelBuffer) -> Void) {
        pendingLock.lock()
        pending.append(cb)
        pendingLock.unlock()
    }

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            guard let self = self, granted else { return }
            self.queue.async {
                self.configure()
                if !self.session.isRunning { self.session.startRunning() }
            }
        }
    }

    func stop() {
        queue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    private func configure() {
        if configured { return }
        session.beginConfiguration()
        session.sessionPreset = .hd1280x720
        guard let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
              let input = try? AVCaptureDeviceInput(device: dev), session.canAddInput(input) else {
            session.commitConfiguration()
            return
        }
        session.addInput(input)
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(output) { session.addOutput(output) }
        session.commitConfiguration()
        configured = true
        applyOrientation(DeviceOrientation.currentInterface())
    }

    private var lastOrientation: UIInterfaceOrientation = .unknown

    /// Tawagin (main thread) para sundan ang orientation ng screen.
    func refreshOrientation() {
        let o = DeviceOrientation.currentInterface()
        if o == lastOrientation { return }
        queue.async { self.applyOrientation(o) }
    }

    private func applyOrientation(_ o: UIInterfaceOrientation) {
        lastOrientation = o
        guard let conn = output.connection(with: .video) else { return }
        let av = AVCaptureVideoOrientation(rawValue: o.rawValue) ?? .landscapeRight
        if conn.isVideoOrientationSupported { conn.videoOrientation = av }
        // Hindi naka-mirror ang frames para sa analysis (kapareho ng CameraX sa Android)
        if conn.isVideoMirroringSupported {
            conn.automaticallyAdjustsVideoMirroring = false
            conn.isVideoMirrored = false
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        pendingLock.lock()
        let cbs = pending
        pending.removeAll()
        pendingLock.unlock()
        for cb in cbs { cb(pb) }

        let now = CFAbsoluteTimeGetCurrent()
        if now - lastRun < minInterval { return }
        lastRun = now
        onFrame?(pb)
    }

    // MARK: - Larawan

    static func jpegData(from pb: CVPixelBuffer, maxSide: CGFloat = 1024, quality: CGFloat = 0.8) -> Data? {
        let ci = CIImage(cvPixelBuffer: pb)
        let ctx = CIContext()
        let w = ci.extent.width
        let h = ci.extent.height
        let scale = min(1.0, maxSide / max(w, h))
        let scaled = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = ctx.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg).jpegData(compressionQuality: quality)
    }

    static func uiImage(from pb: CVPixelBuffer, mirrored: Bool) -> UIImage? {
        let ci = CIImage(cvPixelBuffer: pb)
        let ctx = CIContext()
        guard let cg = ctx.createCGImage(ci, from: ci.extent) else { return nil }
        return UIImage(cgImage: cg, scale: 1, orientation: mirrored ? .upMirrored : .up)
    }
}

// MARK: - Preview (camera display option)

final class PreviewUIView: UIView {
    override class var layerClass: AnyClass { return AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { return layer as! AVCaptureVideoPreviewLayer }

    override func layoutSubviews() {
        super.layoutSubviews()
        previewLayer.videoGravity = .resizeAspectFill
        if let conn = previewLayer.connection, conn.isVideoOrientationSupported {
            let o = DeviceOrientation.currentInterface()
            conn.videoOrientation = AVCaptureVideoOrientation(rawValue: o.rawValue) ?? .landscapeRight
        }
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewUIView {
        let v = PreviewUIView()
        v.previewLayer.session = session
        v.backgroundColor = .black
        return v
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        uiView.setNeedsLayout()
    }
}
