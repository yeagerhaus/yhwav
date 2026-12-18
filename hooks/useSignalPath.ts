import { useEffect, useMemo, useState } from 'react';
import { useAudioStore } from '@/hooks/useAudioStore';
import { formatAudioFormat } from '@/lib/audioFormat';
import TrackPlayer from '@/lib/playerAdapter';
import { buildSignalPath, type SignalQuality } from '@/lib/signalPath';
import type { NativeSignalPath } from '@/modules/yhwav-audio';

/**
 * Polls the native signal-path readout while `enabled`, refreshing immediately on track changes.
 * `resetMeters` clears the native limiter peak meter on each read (one resetting poller at a time).
 */
export function useSignalPath({
	enabled,
	intervalMs,
	resetMeters = false,
}: {
	enabled: boolean;
	intervalMs: number;
	resetMeters?: boolean;
}): NativeSignalPath | null {
	const trackId = useAudioStore((s) => s.currentSong?.id);
	const [data, setData] = useState<NativeSignalPath | null>(null);

	// trackId isn't read inside: it's a dependency so a track change triggers an immediate refresh.
	useEffect(() => {
		if (!enabled) return;
		let cancelled = false;
		const tick = () => {
			TrackPlayer.getSignalPath(resetMeters)
				.then((r) => {
					if (!cancelled) setData(r);
				})
				.catch(() => {});
		};
		tick();
		const id = setInterval(tick, intervalMs);
		return () => {
			cancelled = true;
			clearInterval(id);
		};
	}, [enabled, intervalMs, resetMeters, trackId]);

	return enabled ? data : null;
}

export interface NowPlayingFormat {
	/** e.g. "FLAC · 24-bit · 96 kHz · 4,612 kbps". */
	label: string;
	/** True when the label comes from the engine's decoded source; false = Plex catalog fallback. */
	live: boolean;
	quality?: SignalQuality;
	qualityLabel?: string;
}

/**
 * Format line for the current track: what the engine is actually decoding when its readout matches the
 * current song, otherwise the Plex catalog format. Null for podcasts or when nothing is known.
 */
export function useNowPlayingFormat(enabled = true): NowPlayingFormat | null {
	const currentSong = useAudioStore((s) => s.currentSong);
	const isMusic = !!currentSong && currentSong.source !== 'podcast';
	const native = useSignalPath({ enabled: enabled && isMusic, intervalMs: 2000 });

	return useMemo(() => {
		if (!currentSong || !isMusic) return null;
		const live = native?.trackId === currentSong.id ? buildSignalPath(native, currentSong.audioFormat) : null;
		const label = live?.sourceLabel ?? formatAudioFormat(currentSong.audioFormat);
		if (!label) return null;
		return { label, live: !!live?.sourceLabel, quality: live?.quality, qualityLabel: live?.qualityLabel };
	}, [currentSong, isMusic, native]);
}
