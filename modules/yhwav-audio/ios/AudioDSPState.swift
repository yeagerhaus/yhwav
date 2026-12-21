import Accelerate
import AVFoundation
import os

/// Shared DSP state: EQ, output gain, loudness normalization, mono and an always-on lookahead safety
/// limiter, applied inside the engine's custom render unit.
///
/// Real-time safety: `processAudio` runs on the audio render thread, so it never allocates, never
/// blocks, and never touches Swift collections. Control-side setters write *pending* parameters under a
/// lock; the render thread picks them up with `os_unfair_lock_trylock` (skipping the update for one
/// buffer if the lock is momentarily held) and copies them into render-owned, preallocated storage.
final class AudioDSPState {
	static let shared = AudioDSPState()

	private static let maxBands = 16
	private static let maxChannels = 8
	private static let coeffsPerBand = 5

	/// Limiter: ceiling −0.2 dBFS, ~1.5 ms lookahead, ~200 ms release. The lookahead ring is sized for
	/// 2 ms at 192 kHz.
	private static let limiterCeiling: Float = 0.977
	private static let limiterLookaheadSeconds = 0.0015
	private static let limiterReleaseSeconds = 0.2
	private static let limiterMaxLookahead = 512

	private let lock = os_unfair_lock_t.allocate(capacity: 1)

	// MARK: Control-side (pending) parameters — guarded by `lock`
	private var pendingEqEnabled = false
	private var pendingGainLinear: Float = 1.0
	private var pendingNormalize = false
	private var pendingMono = false
	private var pendingBandCount = 0
	private let pendingCoeffs: UnsafeMutablePointer<Double>
	private var pendingTrackGainLinear: Float = 1.0
	private var pendingVersion: UInt64 = 0
	private var pendingResetFilters = false
	private var pendingLimiterLookahead = 2
	private var pendingLimiterRelease: Float = 0
	private var pendingResetLimiter = true
	// Diagnostics (signal path readout); not consumed by the render thread.
	private var pendingGainDb: Float = 0
	private var pendingTrackGainDb: Float?
	private var pendingSampleRate: Double = 44100
	/// Lowest limiter gain the render thread has published since the last resetting `snapshot`.
	private var pendingMeterMinGain: Float = 1

	// MARK: Render-side state — touched only on the render thread
	private var renderVersion: UInt64 = .max
	private var rEqEnabled = false
	private var rGainLinear: Float = 1.0
	private var rNormalize = false
	private var rMono = false
	private var rBandCount = 0
	/// Normalization: per-track ReplayGain target and the smoothed gain actually applied.
	private var rTrackGainTarget: Float = 1.0
	private var rTrackGainCurrent: Float = 1.0
	private let rCoeffs: UnsafeMutablePointer<Double>
	/// Biquad delay state: [channel][band][z1, z2].
	private let delays: UnsafeMutablePointer<Double>

	// Limiter render state. All storage is preallocated; sizes are copied into instance constants so the
	// render thread never touches lazily-initialized statics.
	private let limCeiling: Float
	private let limMaxLookahead: Int
	private let limMaxChannels: Int
	/// Lookahead L in frames (≥ 2). Audio is delayed by L − 1 frames.
	private var limLookahead = 2
	/// Per-frame release coefficient (one-pole toward unity gain).
	private var limRelease: Float = 0
	/// Delay line: [channel][limMaxLookahead], ring index `limDelayIdx` of length L − 1.
	private let limDelay: UnsafeMutablePointer<Float>
	private var limDelayIdx = 0
	/// Sliding-window minimum of the required gain (monotonic deque over a ring of L + 1 slots).
	private let limHoldPos: UnsafeMutablePointer<Int>
	private let limHoldVal: UnsafeMutablePointer<Float>
	private var limHoldHead = 0
	private var limHoldCount = 0
	/// Moving average of the released gain over L frames.
	private let limBox: UnsafeMutablePointer<Float>
	private var limBoxIdx = 0
	private var limBoxSum: Double = 0
	private var limRelGain: Float = 1
	private var limFrame = 0
	/// Lowest gain applied since the last publish to `pendingMeterMinGain` (render-owned).
	private var limMeterMinGain: Float = 1
	/// Per-channel sample pointers for the current buffer (filled per render call, never reallocated).
	private let limChannels: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
	private let limDummyChannel: UnsafeMutablePointer<Float>

	init() {
		lock.initialize(to: os_unfair_lock())
		let coeffCount = Self.maxBands * Self.coeffsPerBand
		pendingCoeffs = .allocate(capacity: coeffCount)
		pendingCoeffs.initialize(repeating: 0, count: coeffCount)
		rCoeffs = .allocate(capacity: coeffCount)
		rCoeffs.initialize(repeating: 0, count: coeffCount)
		let delayCount = Self.maxChannels * Self.maxBands * 2
		delays = .allocate(capacity: delayCount)
		delays.initialize(repeating: 0, count: delayCount)

		limCeiling = Self.limiterCeiling
		limMaxLookahead = Self.limiterMaxLookahead
		limMaxChannels = Self.maxChannels
		limDelay = .allocate(capacity: limMaxChannels * limMaxLookahead)
		limDelay.initialize(repeating: 0, count: limMaxChannels * limMaxLookahead)
		limHoldPos = .allocate(capacity: limMaxLookahead + 1)
		limHoldPos.initialize(repeating: 0, count: limMaxLookahead + 1)
		limHoldVal = .allocate(capacity: limMaxLookahead + 1)
		limHoldVal.initialize(repeating: 1, count: limMaxLookahead + 1)
		limBox = .allocate(capacity: limMaxLookahead)
		limBox.initialize(repeating: 1, count: limMaxLookahead)
		limDummyChannel = .allocate(capacity: 1)
		limDummyChannel.initialize(to: 0)
		limChannels = .allocate(capacity: limMaxChannels)
		limChannels.initialize(repeating: limDummyChannel, count: limMaxChannels)

		let (lookahead, release) = Self.limiterParameters(sampleRate: 44100)
		pendingLimiterLookahead = lookahead
		pendingLimiterRelease = release
	}

	deinit {
		pendingCoeffs.deallocate()
		rCoeffs.deallocate()
		delays.deallocate()
		limDelay.deallocate()
		limHoldPos.deallocate()
		limHoldVal.deallocate()
		limBox.deallocate()
		limChannels.deallocate()
		limDummyChannel.deallocate()
		lock.deinitialize(count: 1)
		lock.deallocate()
	}

	// MARK: - Control API (any thread except render)

	private func update(_ body: () -> Void) {
		os_unfair_lock_lock(lock)
		body()
		pendingVersion &+= 1
		os_unfair_lock_unlock(lock)
	}

	func setEqEnabled(_ v: Bool) {
		update { pendingEqEnabled = v }
	}

	func setOutputGainDb(_ db: Float) {
		let linear = powf(10.0, db / 20.0)
		update {
			pendingGainLinear = linear
			pendingGainDb = db
		}
	}

	func setNormalizationEnabled(_ v: Bool) {
		update { pendingNormalize = v }
	}

	func setMonoEnabled(_ v: Bool) {
		update { pendingMono = v }
	}

	/// Per-track loudness gain (ReplayGain, dB) applied when normalization is on. Smoothed on the render
	/// thread so track changes and crossfades don't jump in level.
	func setTrackGainDb(_ db: Float?) {
		let clamped = max(-15, min(12, db ?? 0))
		let linear = powf(10.0, clamped / 20.0)
		update {
			pendingTrackGainLinear = linear
			pendingTrackGainDb = db == nil ? nil : clamped
		}
	}

	func setEqualizerBands(_ bands: [(frequency: Float, gain: Float)], sampleRate: Float) {
		let clipped = Array(bands.prefix(Self.maxBands))
		update {
			if clipped.count != pendingBandCount { pendingResetFilters = true }
			pendingBandCount = clipped.count
			for (b, band) in clipped.enumerated() {
				let c = Self.peakingEQCoefficients(frequency: band.frequency, gainDb: band.gain, q: 1.414, sampleRate: sampleRate)
				for k in 0..<Self.coeffsPerBand {
					pendingCoeffs[b * Self.coeffsPerBand + k] = c[k]
				}
			}
		}
	}

	func resetFilterState() {
		update { pendingResetFilters = true }
	}

	/// Call whenever the DSP unit's connection format changes (engine setup / reconnect). Re-derives the
	/// limiter's lookahead and release for the new rate and clears its delay line so no stale audio from
	/// before an engine restart is played.
	func setSampleRate(_ sampleRate: Double) {
		let (lookahead, release) = Self.limiterParameters(sampleRate: sampleRate)
		update {
			pendingLimiterLookahead = lookahead
			pendingLimiterRelease = release
			pendingResetLimiter = true
			pendingSampleRate = sampleRate
		}
	}

	/// Control-side readout for the signal-path diagnostics. With `resetMeter`, the limiter's peak-reduction
	/// meter is cleared after reading, so each resetting read reports the peak since the previous one.
	func snapshot(resetMeter: Bool) -> [String: Any] {
		os_unfair_lock_lock(lock)
		let eq = pendingEqEnabled
		let bands = pendingBandCount
		let gainDb = pendingGainDb
		let normalize = pendingNormalize
		let mono = pendingMono
		let trackGainDb = pendingTrackGainDb
		let lookahead = pendingLimiterLookahead
		let sampleRate = pendingSampleRate
		let meterMinGain = pendingMeterMinGain
		if resetMeter { pendingMeterMinGain = 1 }
		os_unfair_lock_unlock(lock)

		var out: [String: Any] = [
			"eqEnabled": eq,
			"eqBandCount": bands,
			"outputGainDb": Double(gainDb),
			"normalizationEnabled": normalize,
			"monoEnabled": mono,
			"limiterCeilingDb": Double(20 * log10(Self.limiterCeiling)),
			"limiterLookaheadMs": sampleRate > 0 ? Double(lookahead) / sampleRate * 1000 : 0,
			"limiterPeakReductionDb": meterMinGain < 1 ? Double(20 * log10(max(meterMinGain, 1e-6))) : 0,
		]
		if let trackGainDb { out["trackGainDb"] = Double(trackGainDb) }
		return out
	}

	private static func limiterParameters(sampleRate: Double) -> (lookahead: Int, release: Float) {
		let sr = sampleRate > 0 ? sampleRate : 44100
		let lookahead = max(2, min(limiterMaxLookahead, Int((sr * limiterLookaheadSeconds).rounded())))
		let release = Float(1 - exp(-1 / (sr * limiterReleaseSeconds)))
		return (lookahead, release)
	}

	// MARK: - Render thread

	/// Apply all DSP effects to the audio buffer in place. Called on the real-time render thread.
	func processAudio(_ bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: UInt32) {
		let list = UnsafeMutableAudioBufferListPointer(bufferList)
		let bufferCount = list.count
		guard bufferCount > 0, frameCount > 0 else { return }

		syncParametersIfPossible()

		let fc = Int(frameCount)
		if bufferCount > 1 {
			processNonInterleaved(list: list, bufferCount: bufferCount, frameCount: fc)
		} else {
			processInterleaved(list: list, frameCount: fc)
		}
	}

	/// Copy pending parameters into render-owned storage without ever blocking the render thread.
	private func syncParametersIfPossible() {
		guard os_unfair_lock_trylock(lock) else { return }
		// Publish the limiter meter (previous buffers) while we hold the lock anyway.
		if limMeterMinGain < pendingMeterMinGain { pendingMeterMinGain = limMeterMinGain }
		limMeterMinGain = 1
		if pendingVersion != renderVersion {
			rEqEnabled = pendingEqEnabled
			rGainLinear = pendingGainLinear
			rNormalize = pendingNormalize
			rMono = pendingMono
			rTrackGainTarget = pendingTrackGainLinear
			rBandCount = pendingBandCount
			rCoeffs.update(from: pendingCoeffs, count: Self.maxBands * Self.coeffsPerBand)
			if pendingResetFilters {
				delays.update(repeating: 0, count: Self.maxChannels * Self.maxBands * 2)
				pendingResetFilters = false
			}
			limRelease = pendingLimiterRelease
			if pendingResetLimiter || pendingLimiterLookahead != limLookahead {
				limLookahead = pendingLimiterLookahead
				resetLimiter()
				pendingResetLimiter = false
			}
			renderVersion = pendingVersion
		}
		os_unfair_lock_unlock(lock)
	}

	/// Run the EQ cascade in place over one channel. `stride` is 1 for planar data or the channel count
	/// for interleaved data.
	private func applyEQ(samples: UnsafeMutablePointer<Float>, frameCount: Int, stride: Int, channel: Int) {
		let ch = min(channel, Self.maxChannels - 1)
		for b in 0..<rBandCount {
			let c = rCoeffs + b * Self.coeffsPerBand
			let b0 = c[0], b1 = c[1], b2 = c[2], a1 = c[3], a2 = c[4]
			let d = delays + (ch * Self.maxBands + b) * 2
			var z1 = d[0], z2 = d[1]
			var i = 0
			for _ in 0..<frameCount {
				let x = Double(samples[i])
				let y = b0 * x + z1
				z1 = b1 * x - a1 * y + z2
				z2 = b2 * x - a2 * y
				samples[i] = Float(y)
				i += stride
			}
			d[0] = z1
			d[1] = z2
		}
	}

	private func processNonInterleaved(list: UnsafeMutableAudioBufferListPointer, bufferCount: Int, frameCount: Int) {
		if rEqEnabled && rBandCount > 0 {
			for ch in 0..<bufferCount {
				guard let mData = list[ch].mData else { continue }
				applyEQ(samples: mData.assumingMemoryBound(to: Float.self), frameCount: frameCount, stride: 1, channel: ch)
			}
		}

		if rGainLinear != 1.0 {
			var g = rGainLinear
			for ch in 0..<bufferCount {
				guard let mData = list[ch].mData else { continue }
				let samples = mData.assumingMemoryBound(to: Float.self)
				vDSP_vsmul(samples, 1, &g, samples, 1, vDSP_Length(frameCount))
			}
		}

		if rNormalize {
			// Smoothed per-track loudness gain.
			let (gStart, gEnd) = advanceTrackGain(frameCount: frameCount)
			for ch in 0..<bufferCount {
				guard let mData = list[ch].mData else { continue }
				applyRamp(mData.assumingMemoryBound(to: Float.self), frameCount: frameCount, stride: 1, from: gStart, to: gEnd)
			}
		} else {
			rTrackGainCurrent = 1
		}

		if rMono && bufferCount >= 2 {
			// Average across channels frame by frame — no scratch buffer needed.
			let divisor = Float(bufferCount)
			for i in 0..<frameCount {
				var sum: Float = 0
				for ch in 0..<bufferCount {
					if let mData = list[ch].mData { sum += mData.assumingMemoryBound(to: Float.self)[i] }
				}
				let avg = sum / divisor
				for ch in 0..<bufferCount {
					if let mData = list[ch].mData { mData.assumingMemoryBound(to: Float.self)[i] = avg }
				}
			}
		}

		// Always last: nothing downstream may push the signal over the ceiling.
		var limCount = 0
		for ch in 0..<min(bufferCount, limMaxChannels) {
			guard let mData = list[ch].mData else { continue }
			limChannels[limCount] = mData.assumingMemoryBound(to: Float.self)
			limCount += 1
		}
		applyLimiter(channelCount: limCount, frameCount: frameCount, stride: 1)
	}

	private func processInterleaved(list: UnsafeMutableAudioBufferListPointer, frameCount: Int) {
		guard let mData = list[0].mData else { return }
		let channelCount = Int(list[0].mNumberChannels)
		let totalSamples = frameCount * channelCount
		guard totalSamples > 0 else { return }
		let samples = mData.assumingMemoryBound(to: Float.self)

		if rEqEnabled && rBandCount > 0 {
			for ch in 0..<min(channelCount, Self.maxChannels) {
				applyEQ(samples: samples + ch, frameCount: frameCount, stride: channelCount, channel: ch)
			}
		}

		if rGainLinear != 1.0 {
			var g = rGainLinear
			vDSP_vsmul(samples, 1, &g, samples, 1, vDSP_Length(totalSamples))
		}

		if rNormalize {
			let (gStart, gEnd) = advanceTrackGain(frameCount: frameCount)
			for ch in 0..<channelCount {
				applyRamp(samples + ch, frameCount: frameCount, stride: channelCount, from: gStart, to: gEnd)
			}
		} else {
			rTrackGainCurrent = 1
		}

		if rMono && channelCount >= 2 {
			for f in 0..<frameCount {
				let idx = f * channelCount
				var sum: Float = 0
				for ch in 0..<channelCount { sum += samples[idx + ch] }
				let avg = sum / Float(channelCount)
				for ch in 0..<channelCount { samples[idx + ch] = avg }
			}
		}

		// Always last: nothing downstream may push the signal over the ceiling.
		let limCount = min(channelCount, limMaxChannels)
		for ch in 0..<limCount { limChannels[ch] = samples + ch }
		applyLimiter(channelCount: limCount, frameCount: frameCount, stride: channelCount)
	}

	// MARK: - Gain smoothing (render thread)

	/// One-pole smoothing coefficient for a time constant, from the buffer length (assumes ~44.1–48 kHz).
	private func smoothing(frameCount: Int, seconds: Float) -> Float {
		1 - expf(-Float(frameCount) / (46_000 * seconds))
	}

	/// Moves the applied track gain toward its target (~300 ms) and returns the ramp for this buffer.
	private func advanceTrackGain(frameCount: Int) -> (Float, Float) {
		let start = rTrackGainCurrent
		rTrackGainCurrent += (rTrackGainTarget - rTrackGainCurrent) * smoothing(frameCount: frameCount, seconds: 0.3)
		return (start, rTrackGainCurrent)
	}

	// MARK: - Lookahead limiter (render thread)
	//
	// Per frame: required gain r = ceiling / peak (1 when under the ceiling) → minimum of r over the last
	// L frames (hold) → one-pole release toward 1 (never above the hold) → moving average over L frames →
	// applied to the audio delayed by L − 1 frames. Because the hold keeps a peak's r for L frames and the
	// average spans L frames, the averaged gain is ≤ r by the time that peak leaves the delay line, so the
	// output never exceeds the ceiling, and gain changes are linear ramps rather than steps.

	private func resetLimiter() {
		let channelsTimesLookahead = limMaxChannels * limMaxLookahead
		limDelay.update(repeating: 0, count: channelsTimesLookahead)
		limBox.update(repeating: 1, count: limMaxLookahead)
		limBoxSum = Double(limLookahead)
		limBoxIdx = 0
		limDelayIdx = 0
		limHoldHead = 0
		limHoldCount = 0
		limRelGain = 1
		limFrame = 0
	}

	/// Limit `channelCount` channels from `limChannels`, in place. `stride` is 1 for planar data or the
	/// channel count for interleaved data.
	private func applyLimiter(channelCount: Int, frameCount: Int, stride: Int) {
		guard channelCount > 0 else { return }
		let lookahead = limLookahead
		let delayLength = lookahead - 1
		let holdCapacity = limMaxLookahead + 1
		let ceiling = limCeiling
		let release = limRelease
		let invLookahead = 1.0 / Double(lookahead)
		var meterMinGain = limMeterMinGain

		var offset = 0
		for _ in 0..<frameCount {
			var peak: Float = 0
			for ch in 0..<channelCount {
				let a = abs(limChannels[ch][offset])
				if a > peak { peak = a }
			}
			let required: Float = peak > ceiling ? ceiling / peak : 1

			// Hold: push `required`, dropping queued values it dominates, then expire frames older than L.
			let frame = limFrame
			while limHoldCount > 0 {
				let back = (limHoldHead + limHoldCount - 1) % holdCapacity
				if limHoldVal[back] >= required { limHoldCount -= 1 } else { break }
			}
			let tail = (limHoldHead + limHoldCount) % holdCapacity
			limHoldPos[tail] = frame
			limHoldVal[tail] = required
			limHoldCount += 1
			while limHoldPos[limHoldHead] <= frame - lookahead {
				limHoldHead = (limHoldHead + 1) % holdCapacity
				limHoldCount -= 1
			}
			let held = limHoldVal[limHoldHead]

			limRelGain = min(held, limRelGain + (1 - limRelGain) * release)

			limBoxSum += Double(limRelGain) - Double(limBox[limBoxIdx])
			limBox[limBoxIdx] = limRelGain
			limBoxIdx += 1
			if limBoxIdx == lookahead {
				limBoxIdx = 0
				// Re-sum once per window so floating-point drift can't accumulate.
				var sum: Double = 0
				for i in 0..<lookahead { sum += Double(limBox[i]) }
				limBoxSum = sum
			}
			let gain = Float(limBoxSum * invLookahead)
			if gain < meterMinGain { meterMinGain = gain }

			for ch in 0..<channelCount {
				let sample = limChannels[ch] + offset
				let line = limDelay + ch * limMaxLookahead
				let delayed = line[limDelayIdx]
				line[limDelayIdx] = sample.pointee
				sample.pointee = delayed * gain
			}
			limDelayIdx += 1
			if limDelayIdx == delayLength { limDelayIdx = 0 }
			limFrame &+= 1
			offset += stride
		}
		limMeterMinGain = meterMinGain
	}

	/// Multiply one channel by a gain that ramps linearly from `from` to `to` across the buffer.
	private func applyRamp(_ samples: UnsafeMutablePointer<Float>, frameCount: Int, stride: Int, from: Float, to: Float) {
		if from == 1 && to == 1 { return }
		let step = frameCount > 1 ? (to - from) / Float(frameCount - 1) : 0
		var g = from
		var i = 0
		for _ in 0..<frameCount {
			samples[i] *= g
			g += step
			i += stride
		}
	}

	// MARK: - Coefficients (control side)

	private static func peakingEQCoefficients(frequency: Float, gainDb: Float, q: Float, sampleRate: Float) -> [Double] {
		let A = Double(powf(10.0, gainDb / 40.0))
		let w0 = 2.0 * Double.pi * Double(frequency) / Double(sampleRate)
		let sinW0 = sin(w0)
		let cosW0 = cos(w0)
		let alpha = sinW0 / (2.0 * Double(q))

		let b0 = 1.0 + alpha * A
		let b1 = -2.0 * cosW0
		let b2 = 1.0 - alpha * A
		let a0 = 1.0 + alpha / A
		let a1 = -2.0 * cosW0
		let a2 = 1.0 - alpha / A

		return [b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0]
	}
}
