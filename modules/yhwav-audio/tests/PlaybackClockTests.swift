import AVFoundation

// Offline-render tests for PlaybackClock against a real AVAudioPlayerNode. Each case connects the player
// at a fixed "graph" rate and plays files at another rate, which is what happens to a crossfaded or
// gapless next track (the node resamples it). Run via ./run.sh (macOS, no audio hardware needed).

@main
enum PlaybackClockTests {
	static var failures = 0
	static let tolerance = 0.001 // seconds

	static func main() throws {
		let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("yhwav-clock-tests-\(getpid())")
		try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
		defer { try? FileManager.default.removeItem(at: tmp) }

		// 1) Position after 1.000 s rendered, across rate mismatches (graph, file). `oldFormula` is what
		//    AudioEnginePlayer reported before: timeline samples ÷ the file's rate.
		for (graph, file) in [(48000.0, 44100.0), (96000.0, 44100.0), (44100.0, 96000.0), (48000.0, 96000.0), (48000.0, 48000.0)] {
			let url = try makeFile(dir: tmp, rate: file, seconds: 3)
			let r = try Rig(graphRate: graph)
			let f = try AVAudioFile(forReading: url)
			r.player.scheduleFile(f, at: nil)
			r.player.play()
			var clock = PlaybackClock()
			clock.reset()
			r.render(seconds: 1.0)
			let pt = r.playerTime()
			let pos = clock.position(sampleTime: pt.sampleTime, timelineSampleRate: pt.sampleRate)
			let oldFormula = Double(pt.sampleTime) / file
			expect(abs(pos - 1.0) < tolerance,
				   "\(khz(file)) file on \(khz(graph)) graph: 1.000 s rendered → \(fmt(pos)) s (old formula: \(fmt(oldFormula)) s)")
		}

		// 2) Seek: segment from 2.5 s of a 44.1 kHz file on a 48 kHz graph, then 1.000 s rendered → 3.500 s.
		do {
			let f = try AVAudioFile(forReading: try makeFile(dir: tmp, rate: 44100, seconds: 6))
			let r = try Rig(graphRate: 48000)
			let start = AVAudioFramePosition(2.5 * 44100)
			r.player.scheduleSegment(f, startingFrame: start, frameCount: AVAudioFrameCount(f.length - start), at: nil)
			r.player.play()
			var clock = PlaybackClock()
			clock.reset(startSeconds: Double(start) / 44100)
			r.render(seconds: 1.0)
			let pt = r.playerTime()
			let pos = clock.position(sampleTime: pt.sampleTime, timelineSampleRate: pt.sampleRate)
			expect(abs(pos - 3.5) < tolerance, "seek to 2.5 s (44.1 kHz file, 48 kHz graph) + 1.000 s → \(fmt(pos)) s")
		}

		// 3) Gapless: A (44.1 kHz, 2 s) chained with B (96 kHz) on one 48 kHz node. 3.000 s rendered → 1.000 s into B.
		//    Also with A seeked to 0.5 s first (A then contributes 1.5 s, so 2.500 s rendered → 1.000 s into B).
		for seekA in [0.0, 0.5] {
			let a = try AVAudioFile(forReading: try makeFile(dir: tmp, rate: 44100, seconds: 2))
			let b = try AVAudioFile(forReading: try makeFile(dir: tmp, rate: 96000, seconds: 4))
			let r = try Rig(graphRate: 48000)
			let startA = AVAudioFramePosition(seekA * 44100)
			r.player.scheduleSegment(a, startingFrame: startA, frameCount: AVAudioFrameCount(a.length - startA), at: nil)
			r.player.scheduleFile(b, at: nil)
			r.player.play()
			var clock = PlaybackClock()
			clock.reset(startSeconds: seekA)
			r.render(seconds: (2.0 - seekA) + 1.0)
			clock.chainNextTrack(previousTrackDuration: Double(a.length) / 44100, timelineSampleRate: r.player.outputFormat(forBus: 0).sampleRate)
			let pt = r.playerTime()
			let pos = clock.position(sampleTime: pt.sampleTime, timelineSampleRate: pt.sampleRate)
			expect(abs(pos - 1.0) < tolerance, "gapless 44.1 kHz → 96 kHz on 48 kHz graph (A from \(seekA) s): 1.000 s into B → \(fmt(pos)) s")
		}

		// 4) Pure clock arithmetic.
		var c = PlaybackClock()
		c.reset(startSeconds: 10)
		expect(c.position(sampleTime: 0, timelineSampleRate: 48000) == 10, "reset(startSeconds:) anchors at the timeline origin")
		expect(c.position(sampleTime: -5, timelineSampleRate: 48000) == 10, "timeline readings before the anchor clamp to the segment start")
		expect(c.position(sampleTime: 4800, timelineSampleRate: 0) == 10, "zero timeline rate returns the segment start")
		c.chainNextTrack(previousTrackDuration: 12, timelineSampleRate: 48000)
		expect(c.segmentBaseSampleTime == 96000 && c.segmentStartSeconds == 0, "chainNextTrack advances the anchor by the played remainder")

		print(failures == 0 ? "PlaybackClockTests: ALL PASSED" : "PlaybackClockTests: \(failures) FAILED")
		exit(failures == 0 ? 0 : 1)
	}

	// MARK: - Helpers

	final class Rig {
		let engine = AVAudioEngine()
		let player = AVAudioPlayerNode()
		let buffer: AVAudioPCMBuffer
		let rate: Double

		init(graphRate: Double) throws {
			rate = graphRate
			let format = AVAudioFormat(standardFormatWithSampleRate: graphRate, channels: 2)!
			engine.attach(player)
			engine.connect(player, to: engine.mainMixerNode, format: format)
			try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
			try engine.start()
			buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 4096)!
		}

		func render(seconds: Double) {
			var left = Int64((seconds * rate).rounded())
			while left > 0 {
				let n = AVAudioFrameCount(min(4096, left))
				_ = try? engine.renderOffline(n, to: buffer)
				left -= Int64(n)
			}
		}

		func playerTime() -> AVAudioTime {
			player.playerTime(forNodeTime: player.lastRenderTime!)!
		}
	}

	static func makeFile(dir: URL, rate: Double, seconds: Double) throws -> URL {
		let url = dir.appendingPathComponent("tone-\(Int(rate))-\(UUID().uuidString).caf")
		let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
		let file = try AVAudioFile(forWriting: url, settings: format.settings)
		let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * seconds))!
		buf.frameLength = buf.frameCapacity
		for ch in 0..<2 {
			for i in 0..<Int(buf.frameLength) { buf.floatChannelData![ch][i] = Float(0.2 * sin(Double(i) * 0.05)) }
		}
		try file.write(from: buf)
		return url
	}

	static func expect(_ ok: Bool, _ message: String) {
		print((ok ? "PASS " : "FAIL ") + message)
		if !ok { failures += 1 }
	}

	static func fmt(_ v: Double) -> String { String(format: "%.3f", v) }
	static func khz(_ r: Double) -> String { String(format: "%g kHz", r / 1000) }
}
