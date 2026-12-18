import Foundation

/// Maps a deck's player timeline to a position inside the current track.
///
/// `AVAudioPlayerNode` counts its player timeline in the node's *output* sample rate, which can differ
/// from the file's rate: a crossfaded or gapless next track keeps the graph's previous rate and is
/// resampled inside the node. Positions are therefore kept in seconds plus a timeline sample anchor, and
/// timeline samples are only ever divided by the timeline's own rate.
struct PlaybackClock: Equatable {
	/// Position within the track (seconds) at which the current segment starts.
	private(set) var segmentStartSeconds: Double = 0
	/// Player-timeline sample time (node output rate) at which the current segment starts.
	private(set) var segmentBaseSampleTime: Int64 = 0

	/// A new segment begins at the start of the player timeline (after `play()` on a fresh node, or after
	/// `stop()`, which returns the timeline to 0), `startSeconds` into the track.
	mutating func reset(startSeconds: Double = 0) {
		segmentStartSeconds = max(0, startSeconds)
		segmentBaseSampleTime = 0
	}

	/// Gapless chaining on the same node: the previous segment ran from `segmentStartSeconds` to the end of a
	/// track `previousTrackDuration` seconds long; the next track starts at 0 exactly where it ended on the
	/// timeline. Computed from lengths rather than read from the clock when the completion callback arrives,
	/// so callback latency can't leak into the next track's position.
	mutating func chainNextTrack(previousTrackDuration: Double, timelineSampleRate: Double) {
		let playedSeconds = max(0, previousTrackDuration - segmentStartSeconds)
		if timelineSampleRate > 0 {
			segmentBaseSampleTime += Int64((playedSeconds * timelineSampleRate).rounded())
		}
		segmentStartSeconds = 0
	}

	/// Track position for a player-timeline reading (`AVAudioTime.sampleTime` / `.sampleRate` from
	/// `playerTime(forNodeTime:)`).
	func position(sampleTime: Int64, timelineSampleRate: Double) -> Double {
		guard timelineSampleRate > 0 else { return segmentStartSeconds }
		let elapsed = max(0, sampleTime - segmentBaseSampleTime)
		return segmentStartSeconds + Double(elapsed) / timelineSampleRate
	}
}
