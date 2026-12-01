import AVFoundation
import ScreenCaptureKit

final class MeetingRecorder {
    private(set) var isRecording = false
    private(set) var mode: RecordingMode = .audioOnly
    private var startTime: Date?
    private var outputURL: URL?

    private var systemStream: SCStream?
    private var micCaptureSession: AVCaptureSession?
    private var micDelegate: MicCaptureDelegate?
    private var writer: AVAssetWriter?
    private var systemAudioInput: AVAssetWriterInput?
    private var micAudioInput: AVAssetWriterInput?
    private var videoInput: AVAssetWriterInput?
    private var streamDelegate: StreamOutput?

    private var sessionStarted = false
    private let lock = NSLock()
    private var firstTimestamp: CMTime?

    var elapsedTime: TimeInterval {
        guard let startTime, isRecording else { return 0 }
        return Date().timeIntervalSince(startTime)
    }

    static var recordingsDirectory: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents")
            .appendingPathComponent("Meeting Recordings")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Public

    static func listRunningApps() async throws -> [AppInfo] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        var seen = Set<String>()
        var apps: [AppInfo] = []
        for app in content.applications {
            let bid = app.bundleIdentifier
            guard !bid.isEmpty, !seen.contains(bid) else { continue }
            if bid == Bundle.main.bundleIdentifier { continue }
            seen.insert(bid)
            apps.append(AppInfo(id: bid, name: app.applicationName, app: app))
        }
        return apps.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    func start(mode: RecordingMode) async throws {
        guard !isRecording else { return }
        self.mode = mode

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let timestamp = formatter.string(from: Date())

        let isVideo: Bool
        if case .videoOfApp = mode { isVideo = true } else { isVideo = false }

        let ext = isVideo ? "mov" : "m4a"
        let prefix = isVideo ? "Reunião+Tela" : "Reunião"
        let filename = "\(prefix) \(timestamp).\(ext)"
        let url = Self.recordingsDirectory.appendingPathComponent(filename)
        outputURL = url

        let fileType: AVFileType = isVideo ? .mov : .m4a
        let writer = try AVAssetWriter(outputURL: url, fileType: fileType)

        let sysAudioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ]
        let sysAudioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: sysAudioSettings)
        sysAudioInput.expectsMediaDataInRealTime = true
        writer.add(sysAudioInput)
        self.systemAudioInput = sysAudioInput

        let micSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000,
        ]
        let micInput = AVAssetWriterInput(mediaType: .audio, outputSettings: micSettings)
        micInput.expectsMediaDataInRealTime = true
        writer.add(micInput)
        self.micAudioInput = micInput

        if isVideo {
            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: 1920,
                AVVideoHeightKey: 1080,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 3_000_000,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                ],
            ]
            let vidInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            vidInput.expectsMediaDataInRealTime = true
            writer.add(vidInput)
            self.videoInput = vidInput
        }

        self.writer = writer
        self.sessionStarted = false
        self.firstTimestamp = nil
        writer.startWriting()

        try await startSystemCapture(mode: mode)
        try startMicCapture()

        isRecording = true
        startTime = Date()
    }

    func stop() -> URL? {
        guard isRecording else { return nil }
        isRecording = false

        systemStream?.stopCapture()
        systemStream = nil

        micCaptureSession?.stopRunning()
        micCaptureSession = nil
        micDelegate = nil

        systemAudioInput?.markAsFinished()
        micAudioInput?.markAsFinished()
        videoInput?.markAsFinished()

        let url = outputURL
        let group = DispatchGroup()
        group.enter()
        writer?.finishWriting { group.leave() }
        group.wait()

        if let w = writer, w.status == .failed {
            NSLog("AVAssetWriter error: \(w.error?.localizedDescription ?? "unknown")")
        }

        writer = nil
        systemAudioInput = nil
        micAudioInput = nil
        videoInput = nil
        streamDelegate = nil
        startTime = nil
        sessionStarted = false
        firstTimestamp = nil

        return url
    }

    // MARK: - Ensure session started

    private func ensureSessionStarted(sampleBuffer: CMSampleBuffer) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if !sessionStarted {
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard pts.isValid, !pts.isIndefinite else { return false }
            writer?.startSession(atSourceTime: pts)
            firstTimestamp = pts
            sessionStarted = true
            NSLog("Session started at \(pts.seconds)s")
        }
        return true
    }

    // MARK: - System Capture (ScreenCaptureKit)

    private func startSystemCapture(mode: RecordingMode) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)

        let filter: SCContentFilter
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = false
        config.channelCount = 2
        config.sampleRate = 48000

        switch mode {
        case .audioOnly:
            guard let display = content.displays.first else {
                throw RecorderError.noDisplay
            }
            filter = SCContentFilter(display: display, excludingWindows: [])
            config.width = 2
            config.height = 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 1)

        case .videoOfApp(let targetApp):
            guard let display = content.displays.first else {
                throw RecorderError.noDisplay
            }
            let windows = content.windows.filter { $0.owningApplication?.bundleIdentifier == targetApp.bundleIdentifier }
            guard !windows.isEmpty else {
                throw RecorderError.noWindowsForApp(targetApp.applicationName)
            }
            filter = SCContentFilter(display: display, including: windows)
            config.width = 1920
            config.height = 1080
            config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            config.showsCursor = true
        }

        let capturesVideo: Bool
        if case .videoOfApp = mode { capturesVideo = true } else { capturesVideo = false }

        let delegate = StreamOutput { [weak self] sampleBuffer, type in
            guard let self, self.isRecording else { return }
            guard self.ensureSessionStarted(sampleBuffer: sampleBuffer) else { return }

            switch type {
            case .audio:
                if let input = self.systemAudioInput, input.isReadyForMoreMediaData {
                    input.append(sampleBuffer)
                }
            case .screen:
                if capturesVideo, let input = self.videoInput, input.isReadyForMoreMediaData {
                    input.append(sampleBuffer)
                }
            default:
                break
            }
        }
        self.streamDelegate = delegate

        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addStreamOutput(delegate, type: .audio, sampleHandlerQueue: .global(qos: .userInitiated))
        if capturesVideo {
            try stream.addStreamOutput(delegate, type: .screen, sampleHandlerQueue: .global(qos: .userInitiated))
        }
        try await stream.startCapture()
        self.systemStream = stream
    }

    // MARK: - Microphone (AVCaptureSession)

    private func startMicCapture() throws {
        let session = AVCaptureSession()

        guard let mic = AVCaptureDevice.default(for: .audio) else {
            throw RecorderError.noMicrophone
        }

        let micInput = try AVCaptureDeviceInput(device: mic)
        guard session.canAddInput(micInput) else {
            throw RecorderError.noMicrophone
        }
        session.addInput(micInput)

        let audioOutput = AVCaptureAudioDataOutput()
        let delegate = MicCaptureDelegate { [weak self] sampleBuffer in
            guard let self, self.isRecording else { return }
            guard self.ensureSessionStarted(sampleBuffer: sampleBuffer) else { return }
            if let input = self.micAudioInput, input.isReadyForMoreMediaData {
                input.append(sampleBuffer)
            }
        }
        audioOutput.setSampleBufferDelegate(delegate, queue: .global(qos: .userInitiated))
        guard session.canAddOutput(audioOutput) else {
            throw RecorderError.noMicrophone
        }
        session.addOutput(audioOutput)

        self.micDelegate = delegate
        self.micCaptureSession = session
        session.startRunning()
    }
}

// MARK: - Stream Output Delegate

private final class StreamOutput: NSObject, SCStreamOutput {
    let handler: (CMSampleBuffer, SCStreamOutputType) -> Void

    init(handler: @escaping (CMSampleBuffer, SCStreamOutputType) -> Void) {
        self.handler = handler
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        handler(sampleBuffer, type)
    }
}

// MARK: - Mic Capture Delegate

private final class MicCaptureDelegate: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    let handler: (CMSampleBuffer) -> Void

    init(handler: @escaping (CMSampleBuffer) -> Void) {
        self.handler = handler
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        handler(sampleBuffer)
    }
}

// MARK: - Errors

enum RecorderError: LocalizedError {
    case noDisplay
    case noMicrophone
    case noWindowsForApp(String)

    var errorDescription: String? {
        switch self {
        case .noDisplay: return "Nenhum display encontrado para capturar áudio do sistema."
        case .noMicrophone: return "Nenhum microfone disponível."
        case .noWindowsForApp(let name): return "Nenhuma janela encontrada para \(name). O app está aberto?"
        }
    }
}
