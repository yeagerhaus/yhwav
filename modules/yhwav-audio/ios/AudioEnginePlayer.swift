import AVFoundation
import Accelerate
import AudioToolbox
import QuartzCore

// MARK: - Delegate

protocol AudioEnginePlayerDelegate: AnyObject {
	func enginePlayer(_ player: AudioEnginePlayer, didFinishTrack trackId: String)
	func enginePlayer(_ player: AudioEnginePlayer, didEncounterError error: String, trackId: String)
	func enginePlayer(_ player: AudioEnginePlayer, didUpdateLevels levels: [Float])
}

// MARK: - YhwavDSPUnit

private let yhwavDSPDesc = AudioComponentDescription(
	componentType: kAudioUnitType_Effect,
	componentSubType: fourCC("yDSP"),
	componentManufacturer: fourCC("yhwv"),
	componentFlags: 0,
	componentFlagsMask: 0
)

private func fourCC(_ str: String) -> FourCharCode {
	var result: FourCharCode = 0
	for char in str.utf8.prefix(4) {
		result = (result << 8) | FourCharCode(char)
	}
	return result
}

private var dspRegistered = false

final class YhwavDSPUnit: AUAudioUnit {
	private var _inputBusArray: AUAudioUnitBusArray!
	private var _outputBusArray: AUAudioUnitBusArray!
	private var inputBus: AUAudioUnitBus!
	private var _maxFrames: AUAudioFrameCount = 4096

	override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
		try super.init(componentDescription: componentDescription, options: [])
		let defaultFormat = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
		inputBus = try AUAudioUnitBus(format: defaultFormat)
		_inputBusArray = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inputBus])
		_outputBusArray = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [try AUAudioUnitBus(format: defaultFormat)])
	}

	override var inputBusses: AUAudioUnitBusArray { _inputBusArray }
	override var outputBusses: AUAudioUnitBusArray { _outputBusArray }
	override var maximumFramesToRender: AUAudioFrameCount {
		get { _maxFrames }
		set { _maxFrames = newValue }
	}

	override var internalRenderBlock: AUInternalRenderBlock {
		return { actionFlags, timestamp, frameCount, outputBusNumber, outputData, renderEvent, pullInputBlock in
			guard let pull = pullInputBlock else { return kAudioUnitErr_NoConnection }
			let status = pull(actionFlags, timestamp, frameCount, 0, outputData)
			guard status == noErr else { return status }
			AudioDSPState.shared.processAudio(outputData, frameCount: frameCount)
			return noErr
		}
	}
}

// MARK: - AudioEnginePlayer

final class AudioEnginePlayer {
	weak var delegate: AudioEnginePlayerDelegate?

	private var engine: AVAudioEngine!
	private var deckA: AVAudioPlayerNode!
	private var deckB: AVAudioPlayerNode!
	private var mixerNode: AVAudioMixerNode!
	private var timePitchNode: AVAudioUnitTimePitch!
	private var dspNode: AVAudioUnit?
	private let fileCache: AudioFileCache

	/// When false, only deck A is used (deck B silent). When true, A/B alternate for crossfades.
	var crossfadeEnabled: Bool = false {
		didSet {
			if !crossfadeEnabled {
				cancelCrossfadeRamp()
				crossfadeInProgress = false
				crossfadeIdleReady = false
				crossfadeIdleFile = nil
				crossfadeIdleTrackId = nil
				idleNode.stop()
				idleNode.volume = 0
				activeNode.volume = _volume
				resetLowpassFilters()
			}
		}
	}

	/// JS-computed overlap length for the upcoming transition.
	var nextCrossfadeDuration: TimeInterval = 4.0

	/// Volume ramp shape used during a crossfade overlap.
	enum CrossfadeCurve: Int {
		case equalPower = 0 // constant-power (sqrt) — safe default
		case linear = 1 // constant-amplitude
		case logarithmic = 2 // slower onset / quicker tail, more track separation
		case sCurve = 3 // smoothstep-shaped equal-power
	}
	var crossfadeCurve: CrossfadeCurve = .equalPower

	/// Linear gain applied to the incoming deck at the START of the overlap so it enters matched to the
	/// outgoing track's loudness (JS derives it from Plex loudness). It interpolates back to 1.0 by the
	/// end of the ramp so the track settles at its natural level with no post-crossfade jump.
	var nextIncomingTrim: Float = 1.0

	/// Sweep a lowpass down on the outgoing deck across the crossfade tail (user setting, off by default).
	var crossfadeLowpassTailEnabled: Bool = false

	/// User-initiated skips fade the incoming track in instead of hard-cutting.
	var fadeInOnManualSkip: Bool = true
	var manualSkipFadeDuration: TimeInterval = 0.5

	private(set) var currentTrackId: String?
	private var currentFile: AVAudioFile?
	/// Active deck's player timeline → position in the current track (see `PlaybackClock`).
	private var clock = PlaybackClock()
	/// How each loaded track's file was obtained ("download" = user download on disk, "cache" = fetched into
	/// the native cache), for the signal-path readout. Only the current/prepared tracks are kept.
	private var sourceKindByTrack: [String: String] = [:]

	private var nextFile: AVAudioFile?
	private var nextTrackId: String?
	private var isNextScheduled = false

	private var activeDeckIsA: Bool = true
	private var crossfadeIdleFile: AVAudioFile?
	private var crossfadeIdleTrackId: String?
	private var crossfadeIdleReady: Bool = false
	private var crossfadeInProgress: Bool = false
	/// Drives the crossfade volume ramp. A DispatchSourceTimer (not CADisplayLink) so it keeps firing while
	/// the app is backgrounded / the screen is locked.
	private var crossfadeRampTimer: DispatchSourceTimer?
	private var crossfadeRampStartTime: CFTimeInterval = 0
	private var crossfadeRampDurationActive: TimeInterval = 0
	private var crossfadeOutgoingIsA: Bool = true
	private var finishedTrackIdForRamp: String?
	private var crossfadeRampIncomingTrim: Float = 1.0

	/// Per-deck lowpass inserted between each deck and the mixer. Bypassed (transparent) except while a
	/// crossfade tail is sweeping the outgoing deck.
	private var lowpassA: AVAudioUnitEQ?
	private var lowpassB: AVAudioUnitEQ?

	// Manual-skip fade-in ramp state (separate from the crossfade ramp).
	private var fadeInTimer: DispatchSourceTimer?
	private var fadeInStartTime: CFTimeInterval = 0
	private var fadeInDuration: TimeInterval = 0
	private var fadeInDeckIsA: Bool = true

	private var _isPlaying = false {
		didSet { tapPlayingFlag.set(_isPlaying) }
	}
	/// Thread-safe mirror of `_isPlaying` for the level-meter tap (runs off the main thread).
	private let tapPlayingFlag = LockedFlag()
	/// Crossfade progress (0…1) captured when paused mid-crossfade, so resume can continue the ramp.
	private var crossfadePausedProgress: Double = 0
	private var _volume: Float = 1.0
	private var _rate: Float = 1.0

	private var playGeneration: UInt64 = 0
	private var trackEndWallTime: Double = 0
	private var cachedPlaybackSeconds: Double = 0

	// MARK: - Streaming (remote, progressive) state
	//
	// When a remote track isn't already cached we stream it: a `StreamingAudioSource` produces LPCM
	// buffers that a background pump schedules onto the active deck, so audio starts after a short
	// prebuffer instead of a full download. Crossfade/gapless preloading stay on the file path.
	private var streamingSource: StreamingAudioSource?
	private var isStreaming = false
	private var streamReadFormat: AVAudioFormat?
	private var streamingDuration: Double = 0
	private let streamPumpQueue = DispatchQueue(label: "com.yhwav.stream-pump")
	private var streamPumpTimer: DispatchSourceTimer?
	/// Snapshot of the stream being pumped. The pump runs on `streamPumpQueue` and must not read main-thread
	/// state (playGeneration, activeNode, …) directly; main publishes this under a lock instead.
	private struct StreamPumpContext {
		let gen: UInt64
		let source: StreamingAudioSource
		let node: AVAudioPlayerNode
		let trackId: String?
	}
	private let pumpContextLock = NSLock()
	private var _pumpContext: StreamPumpContext?
	private var pumpContext: StreamPumpContext? {
		get { pumpContextLock.lock(); defer { pumpContextLock.unlock() }; return _pumpContext }
		set { pumpContextLock.lock(); _pumpContext = newValue; pumpContextLock.unlock() }
	}
	/// Pump-queue-only state (never touch off `streamPumpQueue`).
	/// After a forward seek past the downloaded data, the node stays stopped (position holds at the
	/// target) until the first buffer at the new position is scheduled; then it's started for this gen.
	private var streamStartPendingGen: UInt64?
	private var streamInFlight = 0
	private var streamSchedulingComplete = false
	private let streamReadBufferSize: AVAudioFrameCount = 8192
	private let maxInFlightStreamBuffers = 16


	init(fileCache: AudioFileCache) {
		self.fileCache = fileCache
	}

	private var activeNode: AVAudioPlayerNode { activeDeckIsA ? deckA : deckB }
	private var idleNode: AVAudioPlayerNode { activeDeckIsA ? deckB : deckA }

	// MARK: - Engine lifecycle

	func setup() {
		if !dspRegistered {
			AUAudioUnit.registerSubclass(YhwavDSPUnit.self, as: yhwavDSPDesc, name: "YhwavDSP", version: 1)
			dspRegistered = true
		}

		engine = AVAudioEngine()
		deckA = AVAudioPlayerNode()
		deckB = AVAudioPlayerNode()
		mixerNode = AVAudioMixerNode()
		timePitchNode = AVAudioUnitTimePitch()
		applyRateToTimePitch()
		let lpA = Self.makeLowpass()
		let lpB = Self.makeLowpass()
		lowpassA = lpA
		lowpassB = lpB

		engine.attach(deckA)
		engine.attach(deckB)
		engine.attach(lpA)
		engine.attach(lpB)
		engine.attach(mixerNode)
		engine.attach(timePitchNode)

		let format = engine.mainMixerNode.outputFormat(forBus: 0)
		AudioDSPState.shared.setSampleRate(format.sampleRate)

		let sem = DispatchSemaphore(value: 0)
		var createdUnit: AVAudioUnit?

		AVAudioUnit.instantiate(with: yhwavDSPDesc, options: []) { unit, error in
			if let error = error {
				yhLog("YhwavAudio: DSP unit instantiation failed: \(error)")
			}
			createdUnit = unit
			sem.signal()
		}
		sem.wait()

		if let unit = createdUnit {
			dspNode = unit
			engine.attach(unit)
			engine.connect(deckA, to: lpA, format: format)
			engine.connect(deckB, to: lpB, format: format)
			engine.connect(lpA, to: mixerNode, format: format)
			engine.connect(lpB, to: mixerNode, format: format)
			engine.connect(mixerNode, to: timePitchNode, format: format)
			engine.connect(timePitchNode, to: unit, format: format)
			engine.connect(unit, to: engine.mainMixerNode, format: format)
			yhLog("YhwavAudio: engine setup dual-deck+lowpass+mixer+DSP format=\(format.sampleRate)Hz/\(format.channelCount)ch")
		} else {
			engine.connect(deckA, to: lpA, format: format)
			engine.connect(deckB, to: lpB, format: format)
			engine.connect(lpA, to: mixerNode, format: format)
			engine.connect(lpB, to: mixerNode, format: format)
			engine.connect(mixerNode, to: timePitchNode, format: format)
			engine.connect(timePitchNode, to: engine.mainMixerNode, format: format)
			yhLog("YhwavAudio: engine setup dual-deck+lowpass+mixer (no DSP) format=\(format.sampleRate)Hz/\(format.channelCount)ch")
		}

		deckB.volume = 0
		deckA.volume = _volume

		// The level-meter tap is installed on demand (setLevelMeteringEnabled) — only while JS is listening.
		// Audio-session interruptions / route changes / media-services resets are handled by the module,
		// which knows which backend (engine or podcast player) is active.

		do {
			try engine.start()
		} catch {
			yhLog("YhwavAudio: engine start failed: \(error)")
		}
	}

	func teardown() {
		yhLog("YhwavAudio: engine teardown")
		cancelActiveDeckFadeIn()
		cancelCrossfadeRamp()
		stopStreaming()
		playGeneration &+= 1
		stopLevelTap()

		deckA?.stop()
		deckB?.stop()
		engine?.stop()

		if let e = engine {
			if let n = deckA { e.detach(n) }
			if let n = deckB { e.detach(n) }
			if let n = lowpassA { e.detach(n) }
			if let n = lowpassB { e.detach(n) }
			if let n = mixerNode { e.detach(n) }
			if let n = timePitchNode { e.detach(n) }
			if let n = dspNode { e.detach(n) }
		}

		engine = nil
		deckA = nil
		deckB = nil
		lowpassA = nil
		lowpassB = nil
		mixerNode = nil
		timePitchNode = nil
		dspNode = nil
		currentFile = nil
		currentTrackId = nil
		clock.reset()
		nextFile = nil
		nextTrackId = nil
		isNextScheduled = false
		crossfadeIdleFile = nil
		crossfadeIdleTrackId = nil
		crossfadeIdleReady = false
		crossfadeInProgress = false
		activeDeckIsA = true
		_isPlaying = false
		cachedPlaybackSeconds = 0
	}

	// MARK: - Crossfade tick (from module progress timer)

	func tickCrossfadeIfNeeded() {
		let dur = currentDuration
		let remaining = dur - currentPosition
		guard crossfadeEnabled, _isPlaying, !crossfadeInProgress, crossfadeIdleReady else { return }
		guard dur > 0, nextCrossfadeDuration > 0 else { return }
		if remaining <= nextCrossfadeDuration {
			beginCrossfadeRamp()
		}
	}

	// MARK: - Playback

	private func loadAudioFile(url: URL, trackId: String, expectedDurationSeconds: Double?, fallbackURL: URL?) async throws -> AVAudioFile {
		do {
			return try await fileCache.getAudioFile(url: url, trackId: trackId, expectedDurationSeconds: expectedDurationSeconds)
		} catch {
			let ns = error as NSError
			if let fb = fallbackURL,
			   ns.domain == AudioFileCache.errorDomain,
			   ns.code == AudioFileCache.durationMismatchCode {
				yhLog("YhwavAudio: transcode too short vs metadata — trying direct file URL trackId=\(trackId)")
				fileCache.evict(trackIds: Set([trackId]))
				return try await fileCache.getAudioFile(url: fb, trackId: trackId, expectedDurationSeconds: expectedDurationSeconds)
			}
			throw error
		}
	}

	/// Main-actor isolated: all deck/file/track state is mutated on the main thread only.
	@MainActor
	func play(url: URL, trackId: String, expectedDurationSeconds: Double? = nil, fallbackURL: URL? = nil, startPaused: Bool = false, startAtSeconds: Double? = nil, fadeInSeconds: Double = 0) async throws {
		guard let deckA = deckA, let engine = engine else { return }

		playGeneration &+= 1
		let gen = playGeneration

		cancelActiveDeckFadeIn()
		cancelCrossfadeRamp()
		crossfadeInProgress = false
		crossfadeIdleReady = false
		crossfadeIdleFile = nil
		crossfadeIdleTrackId = nil
		stopStreaming()
		deckA.stop()
		deckB.stop()
		isNextScheduled = false
		nextFile = nil
		nextTrackId = nil
		activeDeckIsA = true
		deckA.volume = _volume
		deckB.volume = 0

		yhLog("YhwavAudio: play trackId=\(trackId)")

		// Prefer progressive streaming for remote tracks that aren't already on disk, so playback starts
		// after a short prebuffer. Any failure falls through to the full-download path below.
		//
		// Stream the DIRECT original file (`fallbackURL`) rather than the Plex universal transcoder: the
		// transcoder returns a truncated body with no Content-Length and closes after a few seconds, which
		// the stream reader correctly interprets as end-of-track (causing auto-skips). The original is a
		// static file with a real Content-Length and range support, so it streams reliably.
		let streamURL = fallbackURL ?? url
		if !streamURL.isFileURL && !fileCache.hasCached(trackId: trackId) {
			do {
				try await playStreaming(url: streamURL, trackId: trackId, expectedDurationSeconds: expectedDurationSeconds, gen: gen, startPaused: startPaused, startAtSeconds: startAtSeconds, fadeInSeconds: fadeInSeconds)
				return
			} catch {
				// Superseded by a newer play()/skip: surface as cancellation so callers don't emit events.
				guard gen == playGeneration else { throw CancellationError() }
				yhLog("YhwavAudio: stream failed trackId=\(trackId), falling back to download: \(error.localizedDescription)")
			}
		}

		let file: AVAudioFile
		do {
			file = try await loadAudioFile(url: url, trackId: trackId, expectedDurationSeconds: expectedDurationSeconds, fallbackURL: fallbackURL)
		} catch {
			yhLog("YhwavAudio: error trackId=\(trackId): \(error.localizedDescription)")
			throw error
		}

		guard gen == playGeneration else {
			yhLog("YhwavAudio: play trackId=\(trackId) stale (gen \(gen) != \(playGeneration))")
			throw CancellationError()
		}

		reconnectIfNeeded(for: file)

		if !engine.isRunning {
			try engine.start()
		}

		currentFile = file
		currentTrackId = trackId
		noteSourceKind(url.isFileURL ? "download" : "cache", for: trackId)
		let sampleRate = file.processingFormat.sampleRate
		// Start offset (e.g. restoring saved playback position): schedule a segment from that frame.
		let startFrame: AVAudioFramePosition = {
			guard let s = startAtSeconds, s > 0 else { return 0 }
			return max(0, min(AVAudioFramePosition(s * sampleRate), file.length - 1))
		}()
		clock.reset(startSeconds: Double(startFrame) / sampleRate)
		cachedPlaybackSeconds = Double(startFrame) / sampleRate

		let duration = Double(file.length) / sampleRate
		yhLog("YhwavAudio: schedule trackId=\(trackId) duration=\(String(format: "%.1f", duration))s startFrame=\(startFrame) startPaused=\(startPaused) (current)")

		if startFrame > 0 {
			let remainingFrames = AVAudioFrameCount(file.length - startFrame)
			deckA.scheduleSegment(file, startingFrame: startFrame, frameCount: remainingFrames, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
				DispatchQueue.main.async {
					self?.handleTrackCompletion(trackId: trackId, generation: gen)
				}
			}
		} else {
			deckA.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
				DispatchQueue.main.async {
					self?.handleTrackCompletion(trackId: trackId, generation: gen)
				}
			}
		}

		// Restore/prepare loads a track without starting playback; only start the deck when not paused.
		if startPaused {
			_isPlaying = false
		} else {
			deckA.play()
			_isPlaying = true
			if fadeInSeconds > 0 { beginActiveDeckFadeIn(duration: fadeInSeconds) }
		}
		applyRateToTimePitch()

		DispatchQueue.main.async { [weak self] in
			self?.tickCrossfadeIfNeeded()
		}
	}

	// MARK: - Streaming path

	/// True while the current track is being progressively streamed (as opposed to played from a
	/// complete on-disk file). The module uses this to avoid preloading the next track onto a deck
	/// that's busy with streamed buffers.
	var isCurrentStreaming: Bool { isStreaming }
	var isPlaying: Bool { _isPlaying }
	/// The next track already prepared for a seamless transition — either preloaded on the idle deck
	/// (crossfade) or scheduled gaplessly on the active deck. nil if nothing is prepared yet, which tells
	/// the module to (re)attempt preparation once the file is cached.
	var preparedNextTrackId: String? {
		if crossfadeIdleReady { return crossfadeIdleTrackId }
		if isNextScheduled { return nextTrackId }
		return nil
	}

	@MainActor
	private func playStreaming(url: URL, trackId: String, expectedDurationSeconds: Double?, gen: UInt64, startPaused: Bool = false, startAtSeconds: Double? = nil, fadeInSeconds: Double = 0) async throws {
		guard let deckA = deckA, let engine = engine else {
			throw NSError(domain: "AudioEnginePlayer", code: -10, userInfo: [NSLocalizedDescriptionKey: "Engine unavailable"])
		}

		// Canonical LPCM format at the hardware sample rate so scheduled buffers match the deck's
		// connection without an extra mixer conversion.
		let hwRate = engine.mainMixerNode.outputFormat(forBus: 0).sampleRate
		let sr = hwRate > 0 ? hwRate : 44100
		guard let readFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 2, interleaved: false) else {
			throw NSError(domain: "AudioEnginePlayer", code: -11, userInfo: [NSLocalizedDescriptionKey: "Bad read format"])
		}

		guard let source = StreamingAudioSource(url: url, trackId: trackId, readFormat: readFormat, cacheDir: fileCache.cacheDirectory) else {
			throw NSError(domain: "AudioEnginePlayer", code: -12, userInfo: [NSLocalizedDescriptionKey: "Could not open stream"])
		}

		source.start()
		do {
			try await source.prime(minimumSeconds: 2.0, timeout: 25)
		} catch {
			source.cancel()
			throw error
		}

		guard gen == playGeneration else {
			source.cancel()
			throw CancellationError()
		}

		reconnectIfNeeded(toFormat: readFormat)
		if !engine.isRunning { try engine.start() }

		streamingSource = source
		streamReadFormat = readFormat
		isStreaming = true
		currentFile = nil
		currentTrackId = trackId
		clock.reset()
		cachedPlaybackSeconds = 0
		let parsedDuration = source.duration
		streamingDuration = parsedDuration > 0 ? parsedDuration : (expectedDurationSeconds ?? 0)
		activeDeckIsA = true
		deckA.volume = _volume
		deckB?.volume = 0

		// Start offset (e.g. restoring saved playback position): seek the source before pumping so the
		// first scheduled buffers begin at the saved position rather than the top of the file.
		if let s = startAtSeconds, s > 0 {
			let clamped = streamingDuration > 0 ? min(s, streamingDuration) : s
			source.seek(toTime: clamped)
			clock.reset(startSeconds: clamped)
			cachedPlaybackSeconds = clamped
		}

		pumpContext = StreamPumpContext(gen: gen, source: source, node: deckA, trackId: trackId)
		streamPumpQueue.sync {
			streamInFlight = 0
			streamSchedulingComplete = false
			pumpStream(gen: gen)
		}

		// Restore/prepare loads a track without starting playback; only start the deck when not paused.
		if startPaused {
			_isPlaying = false
		} else {
			deckA.play()
			_isPlaying = true
			if fadeInSeconds > 0 { beginActiveDeckFadeIn(duration: fadeInSeconds) }
		}
		applyRateToTimePitch()
		startStreamPump(gen: gen)

		yhLog("YhwavAudio: stream start trackId=\(trackId) dur~=\(Int(streamingDuration))s @\(Int(sr))Hz startPaused=\(startPaused)")
	}

	private func startStreamPump(gen: UInt64) {
		stopStreamPumpTimer()
		let timer = DispatchSource.makeTimerSource(queue: streamPumpQueue)
		timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
		timer.setEventHandler { [weak self] in self?.pumpStream(gen: gen) }
		streamPumpTimer = timer
		timer.resume()
	}

	private func stopStreamPumpTimer() {
		streamPumpTimer?.cancel()
		streamPumpTimer = nil
	}

	/// Runs on `streamPumpQueue`. Tops up the active deck with LPCM buffers up to the in-flight budget.
	private func pumpStream(gen: UInt64) {
		guard let ctx = pumpContext, ctx.gen == gen else { return }
		let source = ctx.source
		while streamInFlight < maxInFlightStreamBuffers {
			switch source.read(frames: streamReadBufferSize) {
			case .data(let buffer):
				let node = ctx.node
				streamInFlight += 1
				node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
					guard let self = self else { return }
					self.streamPumpQueue.async { self.onStreamBufferPlayed(gen: gen) }
				}
				if streamStartPendingGen == gen {
					streamStartPendingGen = nil
					DispatchQueue.main.async { [weak self] in
						guard let self = self, gen == self.playGeneration, self._isPlaying else { return }
						node.play()
					}
				}
			case .waiting:
				return
			case .end:
				streamSchedulingComplete = true
				if streamInFlight == 0 {
					let tid = ctx.trackId
					DispatchQueue.main.async { [weak self] in self?.handleStreamCompletion(trackId: tid, gen: gen) }
				}
				return
			}
		}
	}

	/// Runs on `streamPumpQueue`. A scheduled buffer finished playing.
	private func onStreamBufferPlayed(gen: UInt64) {
		guard let ctx = pumpContext, ctx.gen == gen else { return }
		if streamInFlight > 0 { streamInFlight -= 1 }
		if streamSchedulingComplete {
			if streamInFlight == 0 {
				let tid = ctx.trackId
				DispatchQueue.main.async { [weak self] in self?.handleStreamCompletion(trackId: tid, gen: gen) }
			}
		} else {
			pumpStream(gen: gen)
		}
	}

	private func handleStreamCompletion(trackId: String?, gen: UInt64) {
		guard gen == playGeneration, isStreaming, let trackId = trackId, currentTrackId == trackId else { return }
		// A crossfade out of this streaming track is already handling the handoff; let it finish so we
		// don't double-fire didFinishTrack (which would make JS advance/reload on top of the crossfade).
		if crossfadeInProgress { return }
		stopStreamPumpTimer()
		_isPlaying = false
		// A stream that ended with an error (e.g. an unrecoverable connection drop) is NOT a finished
		// track. Surfacing the error instead of firing didFinishTrack prevents the queue from rapidly
		// auto-skipping through truncated downloads.
		if let err = streamingSource?.error {
			let msg = err.localizedDescription
			yhLog("YhwavAudio: stream error trackId=\(trackId): \(msg)")
			delegate?.enginePlayer(self, didEncounterError: msg, trackId: trackId)
			return
		}
		if let done = streamingSource?.completedFileURL {
			fileCache.registerCachedFile(trackId: trackId, fileURL: done)
		}
		trackEndWallTime = Date().timeIntervalSince1970 * 1000
		yhLog("YhwavAudio: stream ended trackId=\(trackId)")
		delegate?.enginePlayer(self, didFinishTrack: trackId)
	}

	private func seekStreaming(to seconds: Double) {
		guard let source = streamingSource, let deckA = deckA else { return }

		playGeneration &+= 1
		let gen = playGeneration
		stopStreamPumpTimer()

		let clamped = max(0, streamingDuration > 0 ? min(seconds, streamingDuration) : seconds)
		let wasPlaying = _isPlaying

		let node = activeNode
		node.stop()

		// Seeking past the downloaded data: hold the node until audio at the target arrives, so the
		// displayed position matches what's heard.
		let targetBuffered = source.isParsingComplete || source.bufferedSeconds >= clamped + 0.5
		streamPumpQueue.sync {
			streamInFlight = 0
			streamSchedulingComplete = false
			streamStartPendingGen = (wasPlaying && !targetBuffered) ? gen : nil
		}
		source.seek(toTime: clamped)

		clock.reset(startSeconds: clamped)
		cachedPlaybackSeconds = clamped
		deckA.volume = _volume
		deckB?.volume = 0

		pumpContext = StreamPumpContext(gen: gen, source: source, node: node, trackId: currentTrackId)
		streamPumpQueue.sync { self.pumpStream(gen: gen) }
		if wasPlaying && targetBuffered { node.play() }
		startStreamPump(gen: gen)
		yhLog("YhwavAudio: stream seek to=\(String(format: "%.1f", clamped))s")
	}

	private func stopStreaming() {
		guard isStreaming || streamingSource != nil else { return }
		stopStreamPumpTimer()
		if let src = streamingSource {
			if let done = src.completedFileURL, let tid = currentTrackId {
				fileCache.registerCachedFile(trackId: tid, fileURL: done)
			}
			src.cancel()
		}
		pumpContext = nil
		streamingSource = nil
		isStreaming = false
		streamReadFormat = nil
		streamingDuration = 0
		streamPumpQueue.sync {
			streamInFlight = 0
			streamSchedulingComplete = false
			streamStartPendingGen = nil
		}
	}

	@MainActor
	func scheduleNext(url: URL, trackId: String, expectedDurationSeconds: Double? = nil, fallbackURL: URL? = nil, forceGapless: Bool = false) async throws {
		guard deckA != nil else { return }
		let gen = playGeneration

		// Never disturb an in-progress crossfade, and skip redundant re-preparation of the same track.
		// scheduleNextTrack is re-attempted on every progress tick (until the next track is cached), so
		// these guards prevent thrashing the idle deck (crossfade) or double-scheduling (gapless).
		if crossfadeInProgress { return }
		if crossfadeEnabled, !forceGapless, crossfadeIdleReady, crossfadeIdleTrackId == trackId { return }
		if (!crossfadeEnabled || forceGapless), isNextScheduled, nextTrackId == trackId { return }

		let file: AVAudioFile
		do {
			file = try await loadAudioFile(url: url, trackId: trackId, expectedDurationSeconds: expectedDurationSeconds, fallbackURL: fallbackURL)
		} catch {
			yhLog("YhwavAudio: error loading next trackId=\(trackId): \(error.localizedDescription)")
			return
		}

		guard gen == playGeneration else {
			yhLog("YhwavAudio: scheduleNext trackId=\(trackId) stale (gen \(gen) != \(playGeneration))")
			return
		}

		noteSourceKind(url.isFileURL ? "download" : "cache", for: trackId)

		if crossfadeEnabled && !forceGapless {
			let idle = idleNode
			idle.stop()
			crossfadeIdleFile = file
			crossfadeIdleTrackId = trackId
			let dur = Double(file.length) / file.processingFormat.sampleRate
			yhLog("YhwavAudio: crossfade preload trackId=\(trackId) duration=\(String(format: "%.1f", dur))s on idle deck")

			idle.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
				DispatchQueue.main.async {
					self?.handleTrackCompletion(trackId: trackId, generation: gen)
				}
			}
			crossfadeIdleReady = true
			isNextScheduled = false
			nextFile = nil
			nextTrackId = nil

			DispatchQueue.main.async { [weak self] in
				self?.tickCrossfadeIfNeeded()
			}
			return
		}

		nextFile = file
		nextTrackId = trackId

		let frameCount = AVAudioFrameCount(file.length)
		let duration = Double(file.length) / file.processingFormat.sampleRate
		yhLog("YhwavAudio: schedule trackId=\(trackId) duration=\(String(format: "%.1f", duration))s frames=\(frameCount) (next gapless)")

		let node = activeNode
		node.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
			DispatchQueue.main.async {
				self?.handleTrackCompletion(trackId: trackId, generation: gen)
			}
		}
		isNextScheduled = true
	}

	/// Drop a prepared next track that no longer matches the queue (after remove/move/clear). Crossfade:
	/// clear the idle deck. Gapless: AVAudioPlayerNode can't unschedule one segment, so re-anchor the
	/// current track at its current position (which drops the chained next) and let the module reschedule.
	func invalidatePreparedNext(unless expectedNextId: String?) {
		guard let prepared = preparedNextTrackId, prepared != expectedNextId else { return }
		if crossfadeInProgress { return } // never disturb an audible crossfade
		yhLog("YhwavAudio: invalidating stale prepared next \(prepared) (expected \(expectedNextId ?? "none"))")
		if crossfadeIdleReady {
			clearCrossfadeIdle()
		} else if isNextScheduled, !isStreaming {
			seek(to: currentPosition)
		}
	}

	func clearCrossfadeIdle() {
		crossfadeIdleReady = false
		crossfadeIdleFile = nil
		crossfadeIdleTrackId = nil
		idleNode.stop()
	}

	func clearScheduled() {
		cancelCrossfadeRamp()
		stopStreaming()
		playGeneration &+= 1
		deckA.stop()
		deckB.stop()
		currentFile = nil
		currentTrackId = nil
		clock.reset()
		nextFile = nil
		nextTrackId = nil
		isNextScheduled = false
		crossfadeIdleReady = false
		crossfadeIdleFile = nil
		crossfadeIdleTrackId = nil
		crossfadeInProgress = false
		activeDeckIsA = true
		_isPlaying = false
		trackEndWallTime = 0
		cachedPlaybackSeconds = 0
		deckA.volume = _volume
		deckB.volume = 0
	}

	func pause() {
		yhLog("YhwavAudio: pause")
		deckA.pause()
		deckB.pause()
		_isPlaying = false
		if crossfadeInProgress, crossfadeRampTimer != nil, crossfadeRampDurationActive > 0 {
			// Remember how far the ramp got so resume() continues it instead of leaving both decks stuck.
			crossfadePausedProgress = min(1, max(0, (CACurrentMediaTime() - crossfadeRampStartTime) / crossfadeRampDurationActive))
		}
		cancelCrossfadeRamp()
	}

	func resume() {
		guard let deckA = deckA else { return }
		yhLog("YhwavAudio: resume")

		if let engine = engine, !engine.isRunning {
			do { try engine.start() } catch {
				yhLog("YhwavAudio: engine restart failed: \(error)")
				return
			}
		}

		if crossfadeInProgress {
			deckA.play()
			deckB.play()
			// Continue the ramp from where pause() left it.
			crossfadeRampStartTime = CACurrentMediaTime() - crossfadePausedProgress * crossfadeRampDurationActive
			crossfadePausedProgress = 0
			crossfadeRampTimer = Self.makeRampTimer { [weak self] in self?.crossfadeRampStep() }
		} else {
			activeNode.play()
		}
		_isPlaying = true
	}

	func seek(to seconds: Double) {
		if isStreaming {
			seekStreaming(to: seconds)
			return
		}
		guard let file = currentFile, let deckA = deckA, let deckB = deckB, let trackId = currentTrackId else { return }

		cancelCrossfadeRamp()
		crossfadeInProgress = false
		crossfadeIdleReady = false
		crossfadeIdleFile = nil
		crossfadeIdleTrackId = nil

		playGeneration &+= 1
		let gen = playGeneration

		let sampleRate = file.processingFormat.sampleRate
		let targetFrame = AVAudioFramePosition(seconds * sampleRate)
		let clampedFrame = max(0, min(targetFrame, file.length - 1))
		let remainingFrames = AVAudioFrameCount(file.length - clampedFrame)

		yhLog("YhwavAudio: seek trackId=\(trackId) to=\(String(format: "%.1f", seconds))s frame=\(clampedFrame)")

		cachedPlaybackSeconds = Double(clampedFrame) / sampleRate

		let wasPlaying = _isPlaying
		deckA.stop()
		deckB.stop()
		isNextScheduled = false
		nextFile = nil
		nextTrackId = nil

		clock.reset(startSeconds: Double(clampedFrame) / sampleRate)

		let node = activeNode
		node.scheduleSegment(file, startingFrame: clampedFrame, frameCount: remainingFrames, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
			DispatchQueue.main.async {
				self?.handleTrackCompletion(trackId: trackId, generation: gen)
			}
		}

		if !crossfadeEnabled, let nf = nextFile, let nid = nextTrackId {
			let chainNode = activeNode
			chainNode.scheduleFile(nf, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
				DispatchQueue.main.async {
					self?.handleTrackCompletion(trackId: nid, generation: gen)
				}
			}
			isNextScheduled = true
		}

		deckA.volume = activeDeckIsA ? _volume : 0
		deckB.volume = activeDeckIsA ? 0 : _volume

		if wasPlaying {
			node.play()
		}
	}

	// MARK: - State

	var currentPosition: Double {
		if isStreaming {
			let dur = currentDuration
			let node = activeNode
			guard let nodeTime = node.lastRenderTime,
				  nodeTime.isSampleTimeValid,
				  let playerTime = node.playerTime(forNodeTime: nodeTime) else {
				return max(0, cachedPlaybackSeconds)
			}
			var pos = clock.position(sampleTime: playerTime.sampleTime, timelineSampleRate: playerTime.sampleRate)
			if dur > 0 { pos = min(pos, dur) }
			let clamped = max(0, pos)
			cachedPlaybackSeconds = clamped
			return clamped
		}
		guard let file = currentFile else {
			cachedPlaybackSeconds = 0
			return 0
		}
		let dur = Double(file.length) / file.processingFormat.sampleRate
		let node = activeNode
		guard let nodeTime = node.lastRenderTime,
			  nodeTime.isSampleTimeValid,
			  let playerTime = node.playerTime(forNodeTime: nodeTime) else {
			return max(0, min(cachedPlaybackSeconds, dur))
		}
		// Divide by the player timeline's own rate, never the file's: after a crossfade/gapless handoff the
		// node may be resampling this file to a different graph rate.
		let pos = clock.position(sampleTime: playerTime.sampleTime, timelineSampleRate: playerTime.sampleRate)
		let clamped = max(0, min(pos, dur))
		cachedPlaybackSeconds = clamped
		return clamped
	}

	var currentDuration: Double {
		if isStreaming {
			// Parsed duration refines as more of the file downloads; keep the largest known estimate.
			let parsed = streamingSource?.duration ?? 0
			return max(streamingDuration, parsed)
		}
		guard let file = currentFile else { return 0 }
		return Double(file.length) / file.processingFormat.sampleRate
	}

	var volume: Float {
		get { _volume }
		set {
			_volume = max(0, min(1, newValue))
			if crossfadeInProgress {
				return
			}
			activeNode.volume = _volume
			idleNode.volume = 0
			yhLog("YhwavAudio: volume=\(_volume)")
		}
	}

	var rate: Float {
		get { _rate }
		set {
			_rate = max(0.5, min(2.0, newValue))
			applyRateToTimePitch()
			yhLog("YhwavAudio: rate=\(_rate)")
		}
	}

	/// Time-stretching is only needed off 1×; at 1× bypass the unit so the mix passes through untouched
	/// (no phase-vocoder processing, latency or CPU).
	private func applyRateToTimePitch() {
		guard let node = timePitchNode else { return }
		node.rate = _rate
		node.bypass = abs(_rate - 1.0) < 0.001
	}

	// MARK: - Crossfade ramp

	private func beginCrossfadeRamp() {
		guard crossfadeEnabled, crossfadeIdleReady, let idleId = crossfadeIdleTrackId, !crossfadeInProgress else { return }
		guard let outgoing = currentTrackId else { return }

		crossfadeInProgress = true
		crossfadeOutgoingIsA = activeDeckIsA
		finishedTrackIdForRamp = outgoing
		// Never ramp longer than the outgoing track has left, otherwise the incoming deck would sit under
		// full volume after the outgoing audio has already stopped.
		let outgoingRemaining = currentDuration - currentPosition
		let requested = nextCrossfadeDuration
		let clamped = outgoingRemaining.isFinite && outgoingRemaining > 0 ? min(requested, outgoingRemaining) : requested
		crossfadeRampDurationActive = max(0.1, clamped)
		crossfadeRampIncomingTrim = max(0.1, min(4.0, nextIncomingTrim))
		resetLowpassFilters()

		let inc = idleNode
		let out = activeNode

		inc.volume = 0
		out.volume = _volume
		inc.play()

		crossfadeRampStartTime = CACurrentMediaTime()
		crossfadePausedProgress = 0
		cancelCrossfadeRamp()

		crossfadeRampTimer = Self.makeRampTimer { [weak self] in self?.crossfadeRampStep() }
		yhLog("YhwavAudio: crossfade ramp start \(outgoing) → \(idleId) over \(crossfadeRampDurationActive)s curve=\(crossfadeCurve.rawValue) trim=\(crossfadeRampIncomingTrim)")
	}

	/// Volume multipliers for the outgoing/incoming decks at normalized progress `s` (0…1).
	private func crossfadeCurveGains(_ s: Float) -> (out: Float, inc: Float) {
		switch crossfadeCurve {
		case .equalPower:
			return (sqrtf(1.0 - s), sqrtf(s))
		case .linear:
			return (1.0 - s, s)
		case .logarithmic:
			return ((1.0 - s) * (1.0 - s), s * s)
		case .sCurve:
			let e = s * s * (3.0 - 2.0 * s) // smoothstep
			return (sqrtf(1.0 - e), sqrtf(e))
		}
	}

	fileprivate func crossfadeRampStep() {
		guard crossfadeInProgress, crossfadeRampTimer != nil else { return }
		let t = (CACurrentMediaTime() - crossfadeRampStartTime) / crossfadeRampDurationActive
		if t >= 1.0 {
			finishCrossfadeRamp()
			return
		}
		let s = Float(t)
		let (outCurve, inCurve) = crossfadeCurveGains(s)
		// Gain-match: the incoming deck enters at `trim` (matched to the outgoing loudness) and eases
		// back to its natural level (1.0) by the end so there's no jump when the crossfade completes.
		let trim = crossfadeRampIncomingTrim + (1.0 - crossfadeRampIncomingTrim) * s
		let outVol = outCurve * _volume
		let inVol = inCurve * _volume * trim
		if crossfadeOutgoingIsA {
			deckA.volume = outVol
			deckB.volume = inVol
		} else {
			deckB.volume = outVol
			deckA.volume = inVol
		}
		if crossfadeLowpassTailEnabled {
			updateOutgoingLowpass(progress: s)
		}
	}

	/// Sweeps the outgoing deck's lowpass from transparent down into the low-mids across the tail.
	private func updateOutgoingLowpass(progress s: Float) {
		guard let band = (crossfadeOutgoingIsA ? lowpassA : lowpassB)?.bands.first else { return }
		band.bypass = false
		let maxHz: Float = 18000
		let minHz: Float = 1200
		band.frequency = maxHz - (maxHz - minHz) * s
	}

	private func resetLowpassFilters() {
		for band in [lowpassA?.bands.first, lowpassB?.bands.first] {
			band?.bypass = true
			band?.frequency = 20000
		}
	}

	/// ~100 Hz main-queue timer for volume ramps. Unlike CADisplayLink, a dispatch timer keeps firing while
	/// the app is in the background with an active audio session (locked screen), so ramps always complete.
	private static func makeRampTimer(_ step: @escaping () -> Void) -> DispatchSourceTimer {
		let timer = DispatchSource.makeTimerSource(queue: .main)
		timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
		timer.setEventHandler(handler: step)
		timer.resume()
		return timer
	}

	private static func makeLowpass() -> AVAudioUnitEQ {
		let eq = AVAudioUnitEQ(numberOfBands: 1)
		if let band = eq.bands.first {
			band.filterType = .lowPass
			band.frequency = 20000
			band.bypass = true
		}
		return eq
	}

	// MARK: - Manual-skip fade-in

	/// Ramps the active deck's volume 0 → `_volume` so a user-initiated skip eases in instead of
	/// hard-cutting. Runs independently of the crossfade ramp.
	private func beginActiveDeckFadeIn(duration: TimeInterval) {
		cancelActiveDeckFadeIn()
		guard duration > 0 else { return }
		fadeInDeckIsA = activeDeckIsA
		fadeInDuration = duration
		fadeInStartTime = CACurrentMediaTime()
		activeNode.volume = 0
		fadeInTimer = Self.makeRampTimer { [weak self] in self?.fadeInStep() }
	}

	fileprivate func fadeInStep() {
		guard fadeInTimer != nil, fadeInDuration > 0 else { return }
		let node = fadeInDeckIsA ? deckA : deckB
		let t = (CACurrentMediaTime() - fadeInStartTime) / fadeInDuration
		if t >= 1.0 {
			node?.volume = _volume
			cancelActiveDeckFadeIn()
			return
		}
		node?.volume = Float(t) * _volume
	}

	private func cancelActiveDeckFadeIn() {
		fadeInTimer?.cancel()
		fadeInTimer = nil
	}

	private func finishCrossfadeRamp() {
		cancelCrossfadeRamp()

		// If we crossfaded OUT of a streaming track, tear the stream down before handing the active
		// role to the idle (file) deck — otherwise the pump would start scheduling stream buffers onto
		// the newly-active deck.
		if isStreaming { stopStreaming() }

		guard let finishedId = finishedTrackIdForRamp, let idleFile = crossfadeIdleFile, let idleId = crossfadeIdleTrackId else {
			crossfadeInProgress = false
			return
		}

		let outgoingWasA = crossfadeOutgoingIsA
		if outgoingWasA {
			deckA.stop()
			deckA.volume = 0
			deckB.volume = _volume
		} else {
			deckB.stop()
			deckB.volume = 0
			deckA.volume = _volume
		}
		resetLowpassFilters()

		activeDeckIsA = !activeDeckIsA
		currentFile = idleFile
		currentTrackId = idleId
		clock.reset()
		cachedPlaybackSeconds = 0

		crossfadeIdleFile = nil
		crossfadeIdleTrackId = nil
		crossfadeIdleReady = false
		crossfadeInProgress = false
		finishedTrackIdForRamp = nil
		isNextScheduled = false
		nextFile = nil
		nextTrackId = nil

		let now = Date().timeIntervalSince1970 * 1000
		trackEndWallTime = now
		delegate?.enginePlayer(self, didFinishTrack: finishedId)
	}

	private func cancelCrossfadeRamp() {
		crossfadeRampTimer?.cancel()
		crossfadeRampTimer = nil
	}

	// MARK: - Track completion (gapless + crossfade fallback)

	private func handleTrackCompletion(trackId: String, generation: UInt64) {
		guard generation == playGeneration else { return }
		guard trackId == currentTrackId else { return }

		if crossfadeInProgress {
			return
		}

		let now = Date().timeIntervalSince1970 * 1000

		if crossfadeEnabled, crossfadeIdleReady, let nf = crossfadeIdleFile, let nid = crossfadeIdleTrackId {
			yhLog("YhwavAudio: active ended with crossfade idle preloaded → \(nid)")
			activeNode.stop()
			activeDeckIsA.toggle()
			currentFile = nf
			currentTrackId = nid
			clock.reset()
			cachedPlaybackSeconds = 0
			crossfadeIdleFile = nil
			crossfadeIdleTrackId = nil
			crossfadeIdleReady = false
			deckA.volume = activeDeckIsA ? _volume : 0
			deckB.volume = activeDeckIsA ? 0 : _volume
			if _isPlaying {
				activeNode.play()
			}
			trackEndWallTime = now
			delegate?.enginePlayer(self, didFinishTrack: trackId)
			return
		}

		if !crossfadeEnabled, isNextScheduled, let nid = nextTrackId, let nf = nextFile {
			let gap = trackEndWallTime > 0 ? Int(now - trackEndWallTime) : 0
			yhLog("YhwavAudio: transition trackId=\(trackId) → \(nid) gap=\(gap)ms")

			// The next file was chained on the same node, so its timeline continues from where the previous
			// segment ended. The previous track's played remainder is converted at the node's output rate,
			// which may differ from either file's rate.
			let previousDuration = currentFile.map { Double($0.length) / $0.processingFormat.sampleRate } ?? 0
			clock.chainNextTrack(previousTrackDuration: previousDuration, timelineSampleRate: activeNode.outputFormat(forBus: 0).sampleRate)

			currentFile = nf
			currentTrackId = nid
			nextFile = nil
			nextTrackId = nil
			isNextScheduled = false
			cachedPlaybackSeconds = 0
		} else {
			yhLog("YhwavAudio: transition trackId=\(trackId) → end (no next scheduled)")
			_isPlaying = false
		}

		trackEndWallTime = now
		delegate?.enginePlayer(self, didFinishTrack: trackId)
	}

	// MARK: - Signal path (diagnostics)

	private func noteSourceKind(_ kind: String, for trackId: String) {
		let keep: Set<String> = [trackId, currentTrackId, nextTrackId, crossfadeIdleTrackId].reduce(into: []) { set, id in
			if let id { set.insert(id) }
		}
		sourceKindByTrack = sourceKindByTrack.filter { keep.contains($0.key) }
		sourceKindByTrack[trackId] = kind
	}

	/// What the engine is doing with the current track, stage by stage, as raw facts (formats, rates,
	/// states). The JS side turns this into a readable signal path.
	func signalPath() -> [String: Any] {
		guard let engine = engine, deckA != nil, let mixerNode = mixerNode else { return ["engineRunning": false] }
		var out: [String: Any] = [
			"engineRunning": engine.isRunning,
			"isPlaying": _isPlaying,
			"volume": Double(_volume),
			"deckSampleRate": activeNode.outputFormat(forBus: 0).sampleRate,
			"mixerSampleRate": mixerNode.outputFormat(forBus: 0).sampleRate,
			"outputMixerSampleRate": engine.mainMixerNode.outputFormat(forBus: 0).sampleRate,
			"dspUnitPresent": dspNode != nil,
		]
		if let id = currentTrackId { out["trackId"] = id }

		if isStreaming {
			var source: [String: Any] = ["kind": "stream"]
			if let format = streamingSource?.sourceFormat { source.merge(Self.describeEncoded(format)) { _, new in new } }
			out["source"] = source
			if let rate = streamReadFormat?.sampleRate { out["decoderSampleRate"] = rate }
		} else if let file = currentFile {
			var source: [String: Any] = ["kind": currentTrackId.flatMap { sourceKindByTrack[$0] } ?? "cache"]
			source.merge(Self.describeEncoded(file.fileFormat)) { _, new in new }
			let seconds = Double(file.length) / file.processingFormat.sampleRate
			if seconds > 0, let size = (try? FileManager.default.attributesOfItem(atPath: file.url.path))?[.size] as? NSNumber {
				source["bitrateKbps"] = size.doubleValue * 8 / seconds / 1000
			}
			out["source"] = source
			out["decoderSampleRate"] = file.processingFormat.sampleRate
		}

		if let tp = timePitchNode { out["timePitch"] = ["rate": Double(tp.rate), "bypassed": tp.bypass] }
		out["crossfade"] = [
			"enabled": crossfadeEnabled,
			"inProgress": crossfadeInProgress,
			"curve": crossfadeCurve.rawValue,
			"lowpassTail": crossfadeLowpassTailEnabled,
			"nextPrepared": preparedNextTrackId != nil,
		] as [String: Any]
		return out
	}

	/// Codec / rate / channels / source bit depth of an encoded format (file or stream header).
	private static func describeEncoded(_ format: AVAudioFormat) -> [String: Any] {
		let asbd = format.streamDescription.pointee
		var out: [String: Any] = [
			"codec": codecName(asbd.mFormatID),
			"sampleRate": asbd.mSampleRate,
			"channels": Int(asbd.mChannelsPerFrame),
		]
		switch asbd.mFormatID {
		case kAudioFormatLinearPCM:
			if asbd.mBitsPerChannel > 0 { out["bitDepth"] = Int(asbd.mBitsPerChannel) }
		case kAudioFormatAppleLossless, kAudioFormatFLAC:
			// Lossless codecs carry the source PCM depth in the flags (kAppleLosslessFormatFlag_*BitSourceData).
			switch asbd.mFormatFlags {
			case 1: out["bitDepth"] = 16
			case 2: out["bitDepth"] = 20
			case 3: out["bitDepth"] = 24
			case 4: out["bitDepth"] = 32
			default: break
			}
		default:
			break
		}
		return out
	}

	private static func codecName(_ id: AudioFormatID) -> String {
		switch id {
		case kAudioFormatFLAC: return "FLAC"
		case kAudioFormatAppleLossless: return "ALAC"
		case kAudioFormatLinearPCM: return "PCM"
		case kAudioFormatMPEGLayer3: return "MP3"
		case kAudioFormatMPEG4AAC: return "AAC"
		case kAudioFormatMPEG4AAC_HE: return "HE-AAC"
		case kAudioFormatMPEG4AAC_HE_V2: return "HE-AAC v2"
		case kAudioFormatOpus: return "Opus"
		case kAudioFormatAC3: return "AC-3"
		case kAudioFormatEnhancedAC3: return "E-AC-3"
		default:
			let bytes = withUnsafeBytes(of: id.bigEndian) { Array($0) }
			return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "\(id)"
		}
	}

	// MARK: - Format handling

	private func reconnectIfNeeded(for file: AVAudioFile) {
		reconnectIfNeeded(toFormat: file.processingFormat)
	}

	private func reconnectIfNeeded(toFormat fileFormat: AVAudioFormat) {
		guard let engine = engine, let mixer = mixerNode, let timePitchNode = timePitchNode,
		      let lpA = lowpassA, let lpB = lowpassB else { return }
		let currentFormat = deckA.outputFormat(forBus: 0)

		let formatChanged = fileFormat.sampleRate != currentFormat.sampleRate || fileFormat.channelCount != currentFormat.channelCount
		guard formatChanged else { return }

		let wasRunning = engine.isRunning
		if wasRunning { engine.stop() }

		AudioDSPState.shared.setSampleRate(fileFormat.sampleRate)

		engine.disconnectNodeOutput(deckA)
		engine.disconnectNodeOutput(deckB)
		engine.disconnectNodeOutput(lpA)
		engine.disconnectNodeOutput(lpB)
		engine.disconnectNodeOutput(mixer)
		engine.disconnectNodeOutput(timePitchNode)

		engine.connect(deckA, to: lpA, format: fileFormat)
		engine.connect(deckB, to: lpB, format: fileFormat)
		engine.connect(lpA, to: mixer, format: fileFormat)
		engine.connect(lpB, to: mixer, format: fileFormat)
		engine.connect(mixer, to: timePitchNode, format: fileFormat)
		if let dsp = dspNode {
			engine.disconnectNodeOutput(dsp)
			engine.connect(timePitchNode, to: dsp, format: fileFormat)
			engine.connect(dsp, to: engine.mainMixerNode, format: fileFormat)
		} else {
			engine.connect(timePitchNode, to: engine.mainMixerNode, format: fileFormat)
		}

		yhLog("YhwavAudio: engine reconnect format=\(fileFormat.sampleRate)Hz/\(fileFormat.channelCount)ch")

		if wasRunning {
			do { try engine.start() } catch {
				yhLog("YhwavAudio: engine restart after reconnect failed: \(error)")
			}
		}
	}

	// MARK: - Level metering

	private var levelTapInstalled = false

	/// Install/remove the main-mixer tap that feeds `didUpdateLevels`. Off unless a visualizer is listening
	/// and the app is in the foreground, so playback doesn't pay ~43 main-thread dispatches/sec for nothing.
	func setLevelMeteringEnabled(_ enabled: Bool) {
		guard enabled != levelTapInstalled else { return }
		if enabled { installLevelTap() } else { stopLevelTap() }
	}

	private func installLevelTap() {
		guard let engine = engine, !levelTapInstalled else { return }
		let mixer = engine.mainMixerNode
		let format = mixer.outputFormat(forBus: 0)
		guard format.sampleRate > 0 else { return }

		mixer.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
			guard let self = self, self.tapPlayingFlag.get() else { return }
			let levels = Self.computeLevels(buffer: buffer, bandCount: 5)
			DispatchQueue.main.async {
				self.delegate?.enginePlayer(self, didUpdateLevels: levels)
			}
		}
		levelTapInstalled = true
	}

	private func stopLevelTap() {
		guard levelTapInstalled else { return }
		engine?.mainMixerNode.removeTap(onBus: 0)
		levelTapInstalled = false
	}

	static func computeLevels(buffer: AVAudioPCMBuffer, bandCount: Int) -> [Float] {
		guard let channelData = buffer.floatChannelData else {
			return [Float](repeating: 0, count: bandCount)
		}
		let frameLength = Int(buffer.frameLength)
		guard frameLength > 0 else { return [Float](repeating: 0, count: bandCount) }

		let samples = channelData[0]
		var bands = [Float](repeating: 0, count: bandCount)
		let bandFrames = max(1, frameLength / bandCount)

		for b in 0..<bandCount {
			let start = b * bandFrames
			let count = min(bandFrames, frameLength - start)
			guard count > 0 else { continue }
			var rms: Float = 0
			vDSP_rmsqv(samples.advanced(by: start), 1, &rms, vDSP_Length(count))
			bands[b] = min(1, max(0, rms * 4))
		}
		return bands
	}

	deinit {
		teardown()
	}
}

/// Minimal lock-protected Bool for values read off the main thread (e.g. the level-meter tap).
final class LockedFlag {
	private let lock = NSLock()
	private var value = false

	func get() -> Bool {
		lock.lock(); defer { lock.unlock() }
		return value
	}

	func set(_ newValue: Bool) {
		lock.lock(); value = newValue; lock.unlock()
	}
}
