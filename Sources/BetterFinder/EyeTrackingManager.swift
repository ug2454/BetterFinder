import AVFoundation
import Vision

final class EyeTrackingManager: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    var onSample: (([Double]?) -> Void)?

    private let session = AVCaptureSession()
    private let captureQueue = DispatchQueue(label: "BetterFinder.EyeTracking")
    private let landmarksRequest = VNDetectFaceLandmarksRequest()
    private var lastFrameTime: TimeInterval = 0

    func start(completion: @escaping (String?) -> Void) {
        let authorization = AVCaptureDevice.authorizationStatus(for: .video)
        if authorization == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                if granted {
                    self.startCapture(completion: completion)
                } else {
                    DispatchQueue.main.async { completion("Camera access is needed for eye tracking") }
                }
            }
        } else if authorization == .authorized {
            startCapture(completion: completion)
        } else {
            DispatchQueue.main.async { completion("Allow camera access for BetterFinder in System Settings") }
        }
    }

    private func startCapture(completion: @escaping (String?) -> Void) {
        captureQueue.async { [weak self] in
            guard let self else { return }
            if self.session.inputs.isEmpty {
                guard let camera = AVCaptureDevice.default(for: .video),
                      let input = try? AVCaptureDeviceInput(device: camera),
                      self.session.canAddInput(input) else {
                    DispatchQueue.main.async { completion("No usable camera found") }
                    return
                }
                self.session.beginConfiguration()
                self.session.sessionPreset = .high
                self.session.addInput(input)
                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(self, queue: self.captureQueue)
                guard self.session.canAddOutput(output) else {
                    self.session.commitConfiguration()
                    DispatchQueue.main.async { completion("Unable to capture camera video") }
                    return
                }
                self.session.addOutput(output)
                self.session.commitConfiguration()
            }
            if !self.session.isRunning { self.session.startRunning() }
            DispatchQueue.main.async {
                completion(self.session.isRunning ? nil : "Unable to start the camera")
            }
        }
    }

    func stop() {
        captureQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastFrameTime >= 0.1 else { return }
        lastFrameTime = now

        let handler = VNImageRequestHandler(cmSampleBuffer: sampleBuffer, orientation: .up)
        guard (try? handler.perform([landmarksRequest])) != nil,
              let face = landmarksRequest.results?.first,
              let landmarks = face.landmarks,
              let leftEye = landmarks.leftEye?.normalizedPoints,
              let rightEye = landmarks.rightEye?.normalizedPoints,
              let leftPupil = landmarks.leftPupil?.normalizedPoints.first,
              let rightPupil = landmarks.rightPupil?.normalizedPoints.first,
              let left = Self.pupilOffset(leftPupil, in: leftEye),
              let right = Self.pupilOffset(rightPupil, in: rightEye) else {
            DispatchQueue.main.async { [weak self] in self?.onSample?(nil) }
            return
        }

        let features = [1.0, (left.x + right.x) / 2, (left.y + right.y) / 2,
                        Double(face.boundingBox.midX), Double(face.boundingBox.midY)]
        DispatchQueue.main.async { [weak self] in self?.onSample?(features) }
    }

    private static func pupilOffset(_ pupil: CGPoint, in eye: [CGPoint]) -> (x: Double, y: Double)? {
        guard let minX = eye.map(\.x).min(), let maxX = eye.map(\.x).max(),
              let minY = eye.map(\.y).min(), let maxY = eye.map(\.y).max(),
              maxX - minX > 0.001, maxY - minY > 0.001 else { return nil }
        return (Double((pupil.x - minX) / (maxX - minX)),
                Double((pupil.y - minY) / (maxY - minY)))
    }
}

struct EyeCalibrationModel {
    let xCoefficients: [Double]
    let yCoefficients: [Double]

    init?(samples: [(features: [Double], target: CGPoint)]) {
        guard samples.count >= 5 else { return nil }
        let count = 5
        var normal = Array(repeating: Array(repeating: 0.0, count: count), count: count)
        var xValues = Array(repeating: 0.0, count: count)
        var yValues = Array(repeating: 0.0, count: count)
        for sample in samples {
            guard sample.features.count == count else { return nil }
            for row in 0..<count {
                xValues[row] += sample.features[row] * Double(sample.target.x)
                yValues[row] += sample.features[row] * Double(sample.target.y)
                for column in 0..<count {
                    normal[row][column] += sample.features[row] * sample.features[column]
                }
            }
        }
        for index in 1..<count { normal[index][index] += 0.0001 }
        guard let x = Self.solve(normal, xValues), let y = Self.solve(normal, yValues) else { return nil }
        xCoefficients = x
        yCoefficients = y
    }

    func point(for features: [Double]) -> CGPoint? {
        guard features.count == xCoefficients.count else { return nil }
        let x = zip(features, xCoefficients).reduce(0.0) { $0 + $1.0 * $1.1 }
        let y = zip(features, yCoefficients).reduce(0.0) { $0 + $1.0 * $1.1 }
        guard x.isFinite, y.isFinite, (-0.1...1.1).contains(x), (-0.1...1.1).contains(y) else { return nil }
        return CGPoint(x: min(1, max(0, x)), y: min(1, max(0, y)))
    }

    private static func solve(_ matrix: [[Double]], _ values: [Double]) -> [Double]? {
        var a = matrix
        var b = values
        for column in a.indices {
            guard let pivot = (column..<a.count).max(by: { abs(a[$0][column]) < abs(a[$1][column]) }),
                  abs(a[pivot][column]) > 0.0000001 else { return nil }
            a.swapAt(column, pivot)
            b.swapAt(column, pivot)
            let scale = a[column][column]
            for index in column..<a.count { a[column][index] /= scale }
            b[column] /= scale
            for row in a.indices where row != column {
                let factor = a[row][column]
                for index in column..<a.count { a[row][index] -= factor * a[column][index] }
                b[row] -= factor * b[column]
            }
        }
        return b
    }
}
