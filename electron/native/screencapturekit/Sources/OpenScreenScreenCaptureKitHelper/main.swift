import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

struct Rectangle: Decodable {
	let x: Double
	let y: Double
	let width: Double
	let height: Double
}

struct RecordingRequest: Decodable {
	struct Source: Decodable {
		let type: String
		let sourceId: String
		let displayId: UInt32?
		let windowId: UInt32?
		let bounds: Rectangle?
	}

	struct Video: Decodable {
		let fps: Int
		let width: Int
		let height: Int
		let bitrate: Int?
		let hideSystemCursor: Bool
	}

	struct Audio: Decodable {
		struct SystemAudio: Decodable {
			let enabled: Bool
		}

		struct Microphone: Decodable {
			let enabled: Bool
			let deviceId: String?
			let deviceName: String?
			let gain: Double
		}

		let system: SystemAudio
		let microphone: Microphone
	}

	struct Webcam: Decodable {
		let enabled: Bool
		let deviceId: String?
		let deviceName: String?
		let width: Int
		let height: Int
		let fps: Int
	}

	struct Cursor: Decodable {
		let mode: String
	}

	struct Outputs: Decodable {
		let screenPath: String
		let manifestPath: String?
	}

	let schemaVersion: Int?
	let recordingId: Int?
	let source: Source
	let video: Video
	let audio: Audio
	let webcam: Webcam
	let cursor: Cursor
	let outputs: Outputs
}

enum HelperError: Error, CustomStringConvertible {
	case invalidArguments
	case unsupportedMacOS
	case unsupportedFeature(String)
	case sourceNotFound(String)
	case invalidSourceType(String)
	case permissionDenied(String)
	case writerSetupFailed(String)

	var description: String {
		switch self {
		case .invalidArguments:
			return "Expected one JSON recording request argument."
		case .unsupportedMacOS:
			return "ScreenCaptureKit recording requires macOS 13 or newer."
		case .unsupportedFeature(let message):
			return message
		case .sourceNotFound(let message):
			return message
		case .invalidSourceType(let sourceType):
			return "Unsupported source type: \(sourceType)."
		case .permissionDenied(let message):
			return message
		case .writerSetupFailed(let message):
			return message
		}
	}
}

func emit(_ fields: [String: Any]) {
	if let data = try? JSONSerialization.data(withJSONObject: fields, options: []),
		let line = String(data: data, encoding: .utf8)
	{
		print(line)
		fflush(stdout)
	}
}

func emitError(code: String, message: String) {
	emit([
		"event": "error",
		"code": code,
		"message": message,
	])
}

func normalizeDeviceToken(_ value: String) -> String {
	value
		.lowercased()
		.replacingOccurrences(of: "[^a-z0-9]+", with: " ", options: .regularExpression)
		.trimmingCharacters(in: .whitespacesAndNewlines)
}

func scoreDeviceMatch(candidateName: String, candidateId: String, requestedName: String?) -> Int {
	guard let requestedName else {
		return 0
	}
	let requested = normalizeDeviceToken(requestedName)
	if requested.isEmpty {
		return 0
	}

	let candidate = normalizeDeviceToken(candidateName)
	let id = normalizeDeviceToken(candidateId)
	if candidate == requested {
		return 1000
	}
	if candidate.contains(requested) || requested.contains(candidate) {
		return 900
	}
	if id.contains(requested) || requested.contains(id) {
		return 800
	}

	let ignoredWords = Set(["microphone", "mic", "audio", "input", "device", "default"])
	return requested
		.split(separator: " ")
		.filter { $0.count > 1 && !ignoredWords.contains(String($0)) }
		.reduce(0) { score, word in
			let token = String(word)
			if candidate.contains(token) {
				return score + 100
			}
			if id.contains(token) {
				return score + 50
			}
			return score
		}
}

@available(macOS 13.0, *)
final class ScreenCaptureRecorder: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
	private struct CaptureTarget {
		let filter: SCContentFilter
		let width: Int
		let height: Int
		let sourceFrame: CGRect
	}

	private let request: RecordingRequest
	private let sampleQueue = DispatchQueue(label: "app.openscreen.sck-helper.samples")
	private let microphoneQueue = DispatchQueue(label: "app.openscreen.sck-helper.microphone")
	private let stateQueue = DispatchQueue(label: "app.openscreen.sck-helper.state")
	private var stream: SCStream?
	private var microphoneCaptureSession: AVCaptureSession?
	private var writer: AVAssetWriter?
	private var videoInput: AVAssetWriterInput?
	private var systemAudioInput: AVAssetWriterInput?
	private var microphoneAudioInput: AVAssetWriterInput?
	private var audioTrackCount = 0
	private var didStartWriting = false
	private var didEmitRecordingStarted = false
	private var recordingStartTime: CMTime?
	private var isStopping = false
	private var isPaused = false
	private var pauseStartedAt: CMTime?
	private var totalPausedDuration = CMTime.zero
	private var nativeMicrophoneEnabled = false
	private var outputWidth = 1920
	private var outputHeight = 1080
	private var sourceFrame = CGRect.zero
	private let hostClock = CMClockGetHostTimeClock()

	init(request: RecordingRequest) {
		self.request = request
	}

	func start() async throws {
		try ensureRequestedPermissions()

		let content = try await SCShareableContent.excludingDesktopWindows(
			false,
			onScreenWindowsOnly: true
		)
		let target = try makeCaptureTarget(from: content)
		outputWidth = target.width
		outputHeight = target.height
		sourceFrame = target.sourceFrame
		let configuration = makeStreamConfiguration()
		let stream = SCStream(filter: target.filter, configuration: configuration, delegate: self)

		try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
		if request.audio.system.enabled {
			try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
		}
		try setupWriter()
		try setupMicrophoneCaptureIfNeeded()

		self.stream = stream
		emit(["event": "ready", "schemaVersion": 1])
		try await stream.startCapture()
	}

	func stop() async {
		let shouldStop = stateQueue.sync {
			if isStopping {
				return false
			}
			isStopping = true
			return true
		}
		if !shouldStop {
			return
		}

		do {
			try await stream?.stopCapture()
		} catch {
			emit([
				"event": "warning",
				"code": "stop-capture-failed",
				"message": "\(error)",
			])
		}

		stopMicrophoneCaptureIfNeeded()
		await finishWriter()
	}

	func pause() {
		let didPause = stateQueue.sync {
			if isStopping || isPaused {
				return false
			}

			isPaused = true
			pauseStartedAt = CMClockGetTime(hostClock)
			return true
		}

		if didPause {
			emit([
				"event": "recording-paused",
				"timestampMs": Int(Date().timeIntervalSince1970 * 1000),
			])
		}
	}

	func resume() {
		let didResume = stateQueue.sync {
			if isStopping || !isPaused {
				return false
			}

			if let pauseStartedAt {
				let now = CMClockGetTime(hostClock)
				totalPausedDuration = CMTimeAdd(
					totalPausedDuration,
					CMTimeSubtract(now, pauseStartedAt)
				)
			}
			isPaused = false
			pauseStartedAt = nil
			return true
		}

		if didResume {
			emit([
				"event": "recording-resumed",
				"timestampMs": Int(Date().timeIntervalSince1970 * 1000),
			])
		}
	}

	func stream(_ stream: SCStream, didStopWithError error: Error) {
		emitError(code: "capture-stopped-with-error", message: "\(error)")
		Task {
			await stop()
		}
	}

	func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
		guard CMSampleBufferDataIsReady(sampleBuffer) else {
			return
		}
		let pauseState = currentPauseState()
		if pauseState.paused {
			return
		}
		guard let sampleBuffer = retimedSampleBuffer(sampleBuffer, subtracting: pauseState.offset) else {
			return
		}

		if type == .audio {
			appendAudioSampleBuffer(sampleBuffer, to: systemAudioInput)
			return
		}

		guard type == .screen else {
			return
		}
		guard isCompleteFrame(sampleBuffer) else {
			return
		}
		guard let videoInput, let writer else {
			return
		}
		let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
		if !didStartWriting {
			writer.startWriting()
			writer.startSession(atSourceTime: presentationTime)
			stateQueue.sync {
				recordingStartTime = presentationTime
			}
			didStartWriting = true
			startMicrophoneCaptureIfNeeded()
		}

		if videoInput.isReadyForMoreMediaData {
			if videoInput.append(sampleBuffer), !didEmitRecordingStarted {
				didEmitRecordingStarted = true
				emit([
					"event": "recording-started",
					"timestampMs": Int(Date().timeIntervalSince1970 * 1000),
					"width": outputWidth,
					"height": outputHeight,
					"sourceBounds": [
						"x": Double(sourceFrame.origin.x),
						"y": Double(sourceFrame.origin.y),
						"width": Double(sourceFrame.width),
						"height": Double(sourceFrame.height),
					],
				])
			}
		}
	}

	func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
		guard CMSampleBufferDataIsReady(sampleBuffer) else {
			return
		}
		let pauseState = currentPauseState()
		if pauseState.paused {
			return
		}
		guard let sampleBuffer = retimedSampleBuffer(sampleBuffer, subtracting: pauseState.offset) else {
			return
		}
		appendAudioSampleBuffer(sampleBuffer, to: microphoneAudioInput)
	}

	private func ensureRequestedPermissions() throws {
		if !CGPreflightScreenCaptureAccess() {
			let granted = CGRequestScreenCaptureAccess()
			if !granted {
				throw HelperError.permissionDenied("Screen recording permission is required for ScreenCaptureKit capture.")
			}
		}

		if request.audio.microphone.enabled {
			switch AVCaptureDevice.authorizationStatus(for: .audio) {
			case .authorized:
				break
			case .notDetermined:
				let semaphore = DispatchSemaphore(value: 0)
				AVCaptureDevice.requestAccess(for: .audio) { _ in
					semaphore.signal()
				}
				let waitResult = semaphore.wait(timeout: .now() + 30)
				if waitResult == .timedOut || AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
					throw HelperError.permissionDenied("Microphone permission is required for native microphone capture.")
				}
			default:
				throw HelperError.permissionDenied("Microphone permission is required for native microphone capture.")
			}
		}
	}

	private func makeCaptureTarget(from content: SCShareableContent) throws -> CaptureTarget {
		switch request.source.type {
		case "display":
			guard let displayId = request.source.displayId else {
				throw HelperError.sourceNotFound("Display capture requires source.displayId.")
			}
			guard let display = content.displays.first(where: { $0.displayID == displayId }) else {
				throw HelperError.sourceNotFound("No ScreenCaptureKit display found for id \(displayId).")
			}
			let width = Int(CGDisplayPixelsWide(display.displayID))
			let height = Int(CGDisplayPixelsHigh(display.displayID))
			return CaptureTarget(
				filter: SCContentFilter(display: display, excludingWindows: []),
				width: clampCaptureDimension(width, fallback: request.video.width),
				height: clampCaptureDimension(height, fallback: request.video.height),
				sourceFrame: display.frame
			)
		case "window":
			guard let windowId = request.source.windowId else {
				throw HelperError.sourceNotFound("Window capture requires source.windowId.")
			}
			guard let window = content.windows.first(where: { $0.windowID == windowId }) else {
				throw HelperError.sourceNotFound("No ScreenCaptureKit window found for id \(windowId).")
			}
			let candidateDisplay = content.displays.first {
				$0.frame.intersects(window.frame) || $0.frame.contains(CGPoint(x: window.frame.midX, y: window.frame.midY))
			}
			let scaleFactor = Self.scaleFactor(for: candidateDisplay?.displayID ?? CGMainDisplayID())
			let width = Int(window.frame.width) * scaleFactor
			let height = Int(window.frame.height) * scaleFactor
			return CaptureTarget(
				filter: SCContentFilter(desktopIndependentWindow: window),
				width: clampCaptureDimension(width, fallback: request.video.width),
				height: clampCaptureDimension(height, fallback: request.video.height),
				sourceFrame: window.frame
			)
		default:
			throw HelperError.invalidSourceType(request.source.type)
		}
	}

	private func makeStreamConfiguration() -> SCStreamConfiguration {
		let configuration = SCStreamConfiguration()
		configuration.width = outputWidth
		configuration.height = outputHeight
		configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, request.video.fps)))
		configuration.queueDepth = 6
		configuration.showsCursor = !request.video.hideSystemCursor
		configuration.pixelFormat = kCVPixelFormatType_32BGRA
		configuration.sampleRate = 48_000
		configuration.channelCount = 2
		configuration.excludesCurrentProcessAudio = true
		configuration.capturesAudio = request.audio.system.enabled

		nativeMicrophoneEnabled = request.audio.microphone.enabled

		return configuration
	}

	private func setupWriter() throws {
		let outputUrl = URL(fileURLWithPath: request.outputs.screenPath)
		try? FileManager.default.removeItem(at: outputUrl)
		try FileManager.default.createDirectory(
			at: outputUrl.deletingLastPathComponent(),
			withIntermediateDirectories: true
		)

		let writer = try AVAssetWriter(outputURL: outputUrl, fileType: .mp4)
		let settings: [String: Any] = [
			AVVideoCodecKey: AVVideoCodecType.h264,
			AVVideoWidthKey: outputWidth,
			AVVideoHeightKey: outputHeight,
			AVVideoCompressionPropertiesKey: [
				AVVideoAverageBitRateKey: request.video.bitrate ?? 18_000_000,
				AVVideoExpectedSourceFrameRateKey: request.video.fps,
				AVVideoAllowFrameReorderingKey: false,
			],
		]
		let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
		input.expectsMediaDataInRealTime = true

		guard writer.canAdd(input) else {
			throw HelperError.writerSetupFailed("Unable to add H.264 video input to AVAssetWriter.")
		}

		writer.add(input)
		self.writer = writer
		self.videoInput = input
		audioTrackCount = 0

		if request.audio.system.enabled {
			systemAudioInput = try addAudioInput(to: writer, bitRate: 192_000, channelCount: 2)
			audioTrackCount += 1
		}
		if nativeMicrophoneEnabled {
			microphoneAudioInput = try addAudioInput(to: writer, bitRate: 128_000, channelCount: 1)
			audioTrackCount += 1
		}
	}

	private func setupMicrophoneCaptureIfNeeded() throws {
		guard nativeMicrophoneEnabled else {
			return
		}
		guard let device = resolveMicrophoneCaptureDevice() else {
			emit([
				"event": "warning",
				"code": "microphone-unavailable",
				"message": "Unable to resolve the selected microphone device.",
			])
			nativeMicrophoneEnabled = false
			return
		}

		let session = AVCaptureSession()
		session.beginConfiguration()
		defer {
			session.commitConfiguration()
		}

		let input = try AVCaptureDeviceInput(device: device)
		guard session.canAddInput(input) else {
			throw HelperError.writerSetupFailed("Unable to add selected microphone input.")
		}
		session.addInput(input)

		let output = AVCaptureAudioDataOutput()
		output.setSampleBufferDelegate(self, queue: microphoneQueue)
		guard session.canAddOutput(output) else {
			throw HelperError.writerSetupFailed("Unable to add selected microphone output.")
		}
		session.addOutput(output)

		microphoneCaptureSession = session
		emit([
			"event": "microphone-selected",
			"deviceName": device.localizedName,
			"deviceId": device.uniqueID,
			"requestedDeviceName": request.audio.microphone.deviceName ?? "",
			"requestedDeviceId": request.audio.microphone.deviceId ?? "",
		])
	}

	private func startMicrophoneCaptureIfNeeded() {
		guard let microphoneCaptureSession else {
			return
		}
		microphoneQueue.async {
			microphoneCaptureSession.startRunning()
		}
	}

	private func stopMicrophoneCaptureIfNeeded() {
		guard let microphoneCaptureSession else {
			return
		}
		microphoneCaptureSession.stopRunning()
		self.microphoneCaptureSession = nil
	}

	private func finishWriter() async {
		guard let writer else {
			return
		}

		videoInput?.markAsFinished()
		systemAudioInput?.markAsFinished()
		microphoneAudioInput?.markAsFinished()

		await withCheckedContinuation { continuation in
			writer.finishWriting {
				continuation.resume()
			}
		}

		if writer.status == .completed {
			do {
				let outputUrl = URL(fileURLWithPath: request.outputs.screenPath)
				let finalAudioTrackCount = try await mixAudioTracksIfNeeded(at: outputUrl)
				emitRecordingStopped(audioTrackCount: finalAudioTrackCount)
			} catch {
				emitError(code: "audio-mix-failed", message: "\(error)")
			}
		} else {
			emitError(
				code: "writer-failed",
				message: writer.error.map { "\($0)" } ?? "AVAssetWriter failed with status \(writer.status.rawValue)."
			)
		}
	}

	private func emitRecordingStopped(audioTrackCount: Int) {
		emit([
			"event": "recording-stopped",
			"screenPath": request.outputs.screenPath,
			"audioTrackCount": audioTrackCount,
		])
	}

	private func mixAudioTracksIfNeeded(at outputUrl: URL) async throws -> Int {
		guard audioTrackCount > 1 else {
			return audioTrackCount
		}

		let sourceUrl = temporarySiblingUrl(for: outputUrl, suffix: "unmixed")
		let fileManager = FileManager.default
		try? fileManager.removeItem(at: sourceUrl)
		try fileManager.moveItem(at: outputUrl, to: sourceUrl)

		do {
			let mixedTrackCount = try await exportMixedAudioMovie(from: sourceUrl, to: outputUrl)
			try? fileManager.removeItem(at: sourceUrl)
			return mixedTrackCount
		} catch {
			try? fileManager.removeItem(at: outputUrl)
			if fileManager.fileExists(atPath: sourceUrl.path) {
				try? fileManager.moveItem(at: sourceUrl, to: outputUrl)
			}
			throw error
		}
	}

	private func temporarySiblingUrl(for outputUrl: URL, suffix: String) -> URL {
		let extensionName = outputUrl.pathExtension.isEmpty ? "mp4" : outputUrl.pathExtension
		let baseName = outputUrl.deletingPathExtension().lastPathComponent
		return outputUrl
			.deletingLastPathComponent()
			.appendingPathComponent("\(baseName).\(suffix)-\(UUID().uuidString)")
			.appendingPathExtension(extensionName)
	}

	private func exportMixedAudioMovie(from sourceUrl: URL, to outputUrl: URL) async throws -> Int {
		let asset = AVURLAsset(url: sourceUrl)
		let videoTracks = try await asset.loadTracks(withMediaType: .video)
		let audioTracks = try await asset.loadTracks(withMediaType: .audio)
		guard audioTracks.count > 1 else {
			try FileManager.default.moveItem(at: sourceUrl, to: outputUrl)
			return audioTracks.count
		}
		guard let sourceVideoTrack = videoTracks.first else {
			throw HelperError.writerSetupFailed("Unable to mix audio because the recording has no video track.")
		}

		let assetDuration = try await asset.load(.duration)
		let assetTimeRange = CMTimeRange(start: .zero, duration: assetDuration)
		let sourceVideoTrackTimeRange = try await sourceVideoTrack.load(.timeRange)
		let videoTimeRange = sourceVideoTrackTimeRange.duration.isValid && sourceVideoTrackTimeRange.duration > .zero
			? sourceVideoTrackTimeRange
			: assetTimeRange
		let composition = AVMutableComposition()

		guard let videoTrack = composition.addMutableTrack(
			withMediaType: .video,
			preferredTrackID: kCMPersistentTrackID_Invalid
		) else {
			throw HelperError.writerSetupFailed("Unable to create mixed recording video track.")
		}
		try videoTrack.insertTimeRange(videoTimeRange, of: sourceVideoTrack, at: .zero)
		videoTrack.preferredTransform = try await sourceVideoTrack.load(.preferredTransform)

		var audioMixInputParameters: [AVMutableAudioMixInputParameters] = []
		for (index, sourceAudioTrack) in audioTracks.enumerated() {
			let sourceAudioTrackTimeRange = try await sourceAudioTrack.load(.timeRange)
			let audioTimeRange =
				sourceAudioTrackTimeRange.duration.isValid && sourceAudioTrackTimeRange.duration > .zero
					? sourceAudioTrackTimeRange
					: assetTimeRange
			guard let alignedAudioTimeRange = intersectingTimeRange(audioTimeRange, with: videoTimeRange) else {
				continue
			}
			guard let audioTrack = composition.addMutableTrack(
				withMediaType: .audio,
				preferredTrackID: kCMPersistentTrackID_Invalid
			) else {
				throw HelperError.writerSetupFailed("Unable to create mixed recording audio track.")
			}
			let audioInsertionTime = normalizedInsertionTime(
				for: alignedAudioTimeRange,
				relativeTo: videoTimeRange
			)
			try audioTrack.insertTimeRange(alignedAudioTimeRange, of: sourceAudioTrack, at: audioInsertionTime)

			let parameters = AVMutableAudioMixInputParameters(track: audioTrack)
			let volume = index == 0 ? 1.0 : Float(max(0, request.audio.microphone.gain))
			parameters.setVolume(volume, at: .zero)
			audioMixInputParameters.append(parameters)
		}

		let audioMix = AVMutableAudioMix()
		audioMix.inputParameters = audioMixInputParameters

		guard let exportSession = AVAssetExportSession(
			asset: composition,
			presetName: AVAssetExportPresetHighestQuality
		) else {
			throw HelperError.writerSetupFailed("Unable to create mixed recording export session.")
		}
		exportSession.outputURL = outputUrl
		exportSession.outputFileType = .mp4
		exportSession.audioMix = audioMix
		exportSession.shouldOptimizeForNetworkUse = true

		await withCheckedContinuation { continuation in
			exportSession.exportAsynchronously {
				continuation.resume()
			}
		}

		if exportSession.status != .completed {
			throw HelperError.writerSetupFailed(
				exportSession.error.map { "\($0)" } ?? "Mixed recording export failed with status \(exportSession.status.rawValue)."
			)
		}

		let mixedAsset = AVURLAsset(url: outputUrl)
		return try await mixedAsset.loadTracks(withMediaType: .audio).count
	}

	private func normalizedInsertionTime(for sourceTimeRange: CMTimeRange, relativeTo baseTimeRange: CMTimeRange) -> CMTime {
		guard sourceTimeRange.start.isValid, baseTimeRange.start.isValid else {
			return .zero
		}
		let offset = CMTimeSubtract(sourceTimeRange.start, baseTimeRange.start)
		return offset.isValid && offset > .zero ? offset : .zero
	}

	private func intersectingTimeRange(_ timeRange: CMTimeRange, with bounds: CMTimeRange) -> CMTimeRange? {
		guard
			timeRange.start.isValid,
			timeRange.duration.isValid,
			bounds.start.isValid,
			bounds.duration.isValid
		else {
			return nil
		}

		let timeRangeEnd = CMTimeAdd(timeRange.start, timeRange.duration)
		let boundsEnd = CMTimeAdd(bounds.start, bounds.duration)
		guard timeRangeEnd.isValid, boundsEnd.isValid else {
			return nil
		}

		let start = timeRange.start > bounds.start ? timeRange.start : bounds.start
		let end = timeRangeEnd < boundsEnd ? timeRangeEnd : boundsEnd
		guard end > start else {
			return nil
		}

		return CMTimeRangeFromTimeToTime(start: start, end: end)
	}

	private func addAudioInput(to writer: AVAssetWriter, bitRate: Int, channelCount: Int) throws -> AVAssetWriterInput {
		let settings: [String: Any] = [
			AVFormatIDKey: kAudioFormatMPEG4AAC,
			AVSampleRateKey: 48_000,
			AVNumberOfChannelsKey: channelCount,
			AVEncoderBitRateKey: bitRate,
		]
		let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
		input.expectsMediaDataInRealTime = true

		guard writer.canAdd(input) else {
			throw HelperError.writerSetupFailed("Unable to add AAC audio input to AVAssetWriter.")
		}

		writer.add(input)
		return input
	}

	private func appendAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer, to input: AVAssetWriterInput?) {
		guard let recordingStartTime = currentRecordingStartTime() else {
			return
		}
		let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
		if presentationTime.isValid && presentationTime < recordingStartTime {
			return
		}
		guard let input, input.isReadyForMoreMediaData else {
			return
		}

		input.append(sampleBuffer)
	}

	private func currentRecordingStartTime() -> CMTime? {
		stateQueue.sync {
			recordingStartTime
		}
	}

	private func currentPauseState() -> (paused: Bool, offset: CMTime) {
		stateQueue.sync {
			(isPaused, totalPausedDuration)
		}
	}

	private func retimedSampleBuffer(_ sampleBuffer: CMSampleBuffer, subtracting offset: CMTime) -> CMSampleBuffer? {
		if !offset.isValid || offset == .zero {
			return sampleBuffer
		}

		let sampleCount = CMSampleBufferGetNumSamples(sampleBuffer)
		if sampleCount <= 0 {
			return sampleBuffer
		}

		var timing = Array(repeating: CMSampleTimingInfo(), count: sampleCount)
		let timingStatus = CMSampleBufferGetSampleTimingInfoArray(
			sampleBuffer,
			entryCount: sampleCount,
			arrayToFill: &timing,
			entriesNeededOut: nil
		)
		if timingStatus != noErr {
			emit([
				"event": "warning",
				"code": "sample-retime-failed",
				"message": "Unable to read sample timing info: \(timingStatus).",
			])
			return sampleBuffer
		}

		for index in timing.indices {
			if timing[index].presentationTimeStamp.isValid {
				timing[index].presentationTimeStamp = CMTimeSubtract(
					timing[index].presentationTimeStamp,
					offset
				)
			}
			if timing[index].decodeTimeStamp.isValid {
				timing[index].decodeTimeStamp = CMTimeSubtract(timing[index].decodeTimeStamp, offset)
			}
		}

		var retimedBuffer: CMSampleBuffer?
		let copyStatus = CMSampleBufferCreateCopyWithNewTiming(
			allocator: kCFAllocatorDefault,
			sampleBuffer: sampleBuffer,
			sampleTimingEntryCount: sampleCount,
			sampleTimingArray: &timing,
			sampleBufferOut: &retimedBuffer
		)
		if copyStatus != noErr {
			emit([
				"event": "warning",
				"code": "sample-retime-failed",
				"message": "Unable to copy sample timing info: \(copyStatus).",
			])
			return sampleBuffer
		}

		return retimedBuffer
	}

	private func isCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
		guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
			sampleBuffer,
			createIfNecessary: false
		) as? [[SCStreamFrameInfo: Any]],
			let attachment = attachments.first,
			let statusRawValue = attachment[SCStreamFrameInfo.status] as? Int,
			let status = SCFrameStatus(rawValue: statusRawValue)
		else {
			return true
		}

		return status == .complete
	}

	private func clampCaptureDimension(_ value: Int, fallback: Int) -> Int {
		let requested = max(2, fallback)
		let candidate = value > 0 ? value : requested
		let clamped = min(candidate, requested)
		return max(2, clamped - (clamped % 2))
	}

	private static func scaleFactor(for displayId: CGDirectDisplayID) -> Int {
		guard let mode = CGDisplayCopyDisplayMode(displayId) else {
			return 1
		}

		return max(1, mode.pixelWidth / max(1, mode.width))
	}

	private func resolveMicrophoneCaptureDevice() -> AVCaptureDevice? {
		let discoverySession = AVCaptureDevice.DiscoverySession(
			deviceTypes: [.builtInMicrophone, .externalUnknown],
			mediaType: .audio,
			position: .unspecified
		)
		let devices = discoverySession.devices

		if let deviceName = request.audio.microphone.deviceName?.trimmingCharacters(in: .whitespacesAndNewlines),
			!deviceName.isEmpty,
			let device = devices.first(where: { $0.localizedName == deviceName })
		{
			return device
		}

		if let deviceId = request.audio.microphone.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines),
			!deviceId.isEmpty,
			let device = devices.first(where: { $0.uniqueID == deviceId })
		{
			return device
		}

		let requestedName = request.audio.microphone.deviceName?.trimmingCharacters(in: .whitespacesAndNewlines)
		let requestedId = request.audio.microphone.deviceId?.trimmingCharacters(in: .whitespacesAndNewlines)
		let bestByName = devices
			.map { device in
				(
					device,
					max(
						scoreDeviceMatch(
							candidateName: device.localizedName,
							candidateId: device.uniqueID,
							requestedName: requestedName
						),
						scoreDeviceMatch(
							candidateName: device.localizedName,
							candidateId: device.uniqueID,
							requestedName: requestedId
						)
					)
				)
			}
			.max { left, right in left.1 < right.1 }
		if let bestByName, bestByName.1 > 0 {
			return bestByName.0
		}

		return AVCaptureDevice.default(for: .audio) ?? devices.first
	}
}

@main
struct OpenScreenScreenCaptureKitHelper {
	static func main() async {
		do {
			guard CommandLine.arguments.count == 2 else {
				throw HelperError.invalidArguments
			}

			guard #available(macOS 13.0, *) else {
				throw HelperError.unsupportedMacOS
			}

			let requestData = Data(CommandLine.arguments[1].utf8)
			let decoder = JSONDecoder()
			let request = try decoder.decode(RecordingRequest.self, from: requestData)
			let recorder = ScreenCaptureRecorder(request: request)
			let stopTask = Task.detached {
				while let line = readLine() {
					let command = line.trimmingCharacters(in: .whitespacesAndNewlines)
					switch command {
					case "pause":
						recorder.pause()
					case "resume":
						recorder.resume()
					case "stop":
						await recorder.stop()
						exit(0)
					default:
						break
					}
				}
			}

			try await recorder.start()
			await stopTask.value
		} catch let error as HelperError {
			emitError(code: "helper-error", message: error.description)
			exit(1)
		} catch {
			emitError(code: "helper-error", message: "\(error)")
			exit(1)
		}
	}
}
