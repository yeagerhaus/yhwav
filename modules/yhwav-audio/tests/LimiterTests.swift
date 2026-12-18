import AVFoundation
import Foundation

// Tests for the always-on lookahead limiter in AudioDSPState, driving the real processAudio with planar
// stereo buffers as the engine's DSP unit does. Run via ./run.sh (macOS).

@main
enum LimiterTests {
	static func main() {
		let ceiling: Float = 0.977
		var failures = 0
		func check(_ ok: Bool, _ msg: String) {
			print((ok ? "PASS " : "FAIL ") + msg)
			if !ok { failures += 1 }
		}

		/// Process `left`/`right` in chunks of `chunk` frames; returns outputs.
		func run(_ dsp: AudioDSPState, _ left: [Float], _ right: [Float], chunk: Int) -> ([Float], [Float]) {
			var outL = [Float](), outR = [Float]()
			let abl = AudioBufferList.allocate(maximumBuffers: 2)
			defer { free(abl.unsafeMutablePointer) }
			let bufL = UnsafeMutablePointer<Float>.allocate(capacity: chunk)
			let bufR = UnsafeMutablePointer<Float>.allocate(capacity: chunk)
			defer { bufL.deallocate(); bufR.deallocate() }
			var pos = 0
			while pos < left.count {
				let n = min(chunk, left.count - pos)
				for i in 0..<n { bufL[i] = left[pos + i]; bufR[i] = right[pos + i] }
				abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: bufL)
				abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: bufR)
				dsp.processAudio(abl.unsafeMutablePointer, frameCount: UInt32(n))
				for i in 0..<n { outL.append(bufL[i]); outR.append(bufR[i]) }
				pos += n
			}
			return (outL, outR)
		}

		let sr = 48000.0
		let L = Int((sr * 0.0015).rounded()) // 72
		let delay = L - 1

		// 1) Quiet material passes through bit-exact, delayed by L − 1 frames.
		do {
			let dsp = AudioDSPState()
			dsp.setSampleRate(sr)
			let n = 48000
			let l = (0..<n).map { Float(0.5 * sin(Double($0) * 0.031)) }
			let r = (0..<n).map { Float(0.4 * sin(Double($0) * 0.017 + 1)) }
			let (ol, orr) = run(dsp, l, r, chunk: 512)
			var exact = true
			for i in delay..<n where ol[i] != l[i - delay] || orr[i] != r[i - delay] { exact = false; break }
			let leadingZeros = ol[0..<delay].allSatisfy { $0 == 0 }
			check(exact && leadingZeros, "under-ceiling signal is bit-exact, delayed by \(delay) frames")
		}

		// 2) Two summed loud masters (+6 dB over full scale, correlated) never exceed the ceiling, across buffer sizes.
		for chunk in [64, 512, 1024, 4096, 333] {
			let dsp = AudioDSPState()
			dsp.setSampleRate(sr)
			let n = 96000
			var l = [Float](repeating: 0, count: n), r = l
			for i in 0..<n {
				let t = Double(i) / sr
				let body = 0.99 * sin(2 * .pi * 110 * t) + 0.3 * sin(2 * .pi * 3000 * t)
				let env = i < n / 2 ? Double(i) / Double(n / 2) : 1 // rises into a 2× overlap sum
				l[i] = Float(body * (1 + env))
				r[i] = Float(body * (1 + env) * 0.9)
			}
			// Isolated full-scale-ish transients on top (worst case for a no-lookahead limiter).
			for k in stride(from: 1000, to: n, by: 7919) { l[k] = 3.5; r[k] = -3.2 }
			let (ol, orr) = run(dsp, l, r, chunk: chunk)
			let peak = max(ol.map(abs).max()!, orr.map(abs).max()!)
			check(peak <= ceiling + 1e-5, "chunk \(chunk): output peak \(String(format: "%.5f", peak)) ≤ ceiling \(ceiling)")
		}

		// 3) Gain moves as a ramp: with a constant-amplitude DC input, the applied gain (out/in) never steps by
		//    more than a single linear-attack increment, even when a 12 dB over arrives in one sample.
		do {
			let dsp = AudioDSPState()
			dsp.setSampleRate(sr)
			let n = 20000
			var l = [Float](repeating: 0.5, count: n)
			for i in 5000..<15000 { l[i] = 2.0 } // instant +12 dB step
			let (ol, _) = run(dsp, l, l, chunk: 512)
			var maxStep: Float = 0
			var prevGain: Float = 1
			for i in (delay + 1)..<n {
				let g = ol[i] / l[i - delay]
				maxStep = max(maxStep, abs(g - prevGain))
				prevGain = g
			}
			// Full attack (1 → 0.4885) spread over L frames → ≈ 0.0071 per frame; anything near 0.5 would be a step.
			let bound: Float = (1 - ceiling / 2.0) / Float(L) * 1.01
			check(maxStep <= bound, "largest per-frame gain change \(String(format: "%.5f", maxStep)) ≤ \(String(format: "%.5f", bound)) (no steps)")
			let peak = ol.map(abs).max()!
			check(peak <= ceiling + 1e-5, "step input output peak \(String(format: "%.5f", peak)) ≤ ceiling")
			// Release: 200 ms time constant → back above −1 dB within ~0.6 s after the over ends.
			let recovered = ol[min(n - 1, 15000 + delay + Int(0.1 * sr))] / 0.5
			check(recovered > 0.6 && recovered < 1.0, "release is gradual (gain \(String(format: "%.3f", recovered)) 100 ms after the over)")
		}

		// 4) Sample-rate change resets the delay line (no stale audio) and adopts the new lookahead.
		do {
			let dsp = AudioDSPState()
			dsp.setSampleRate(sr)
			_ = run(dsp, [Float](repeating: 0.9, count: 2000), [Float](repeating: 0.9, count: 2000), chunk: 256)
			dsp.setSampleRate(96000)
			let L96 = Int((96000 * 0.0015).rounded())
			let (ol, _) = run(dsp, [Float](repeating: 0.1, count: 1000), [Float](repeating: 0.1, count: 1000), chunk: 256)
			let stale = ol[0..<(L96 - 1)].contains { $0 != 0 }
			check(!stale && ol[L96 - 1] == 0.1, "rate change clears the delay line; new delay \(L96 - 1) frames")
		}

		// 5) Cost: 10 s of stereo at 48 kHz in 1024-frame buffers.
		do {
			let dsp = AudioDSPState()
			dsp.setSampleRate(sr)
			let n = 480000
			let l = (0..<n).map { Float(1.5 * sin(Double($0) * 0.05)) }
			let t0 = Date()
			_ = run(dsp, l, l, chunk: 1024)
			let elapsed = Date().timeIntervalSince(t0)
			print(String(format: "INFO 10 s stereo @48k (incl. harness copies): %.1f ms", elapsed * 1000))
		}

		print(failures == 0 ? "LimiterTests: ALL PASSED" : "LimiterTests: \(failures) FAILED")
		exit(failures == 0 ? 0 : 1)
	}
}
