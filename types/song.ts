import type { AudioFormat } from '@/lib/audioFormat';

/**
 * Per-track loudness from Plex Stream analysis (LUFS, ReplayGain, etc.). Each field is undefined when
 * Plex didn't report it; 0 is a real value (e.g. 0 dB gain), never a stand-in for "missing".
 */
export type LoudnessData = {
	loudness?: number;
	gain?: number;
	peak?: number;
	lra?: number;
	albumGain?: number;
	albumPeak?: number;
	albumRange?: number;
};

export type Song = {
	id: string;
	title: string;
	artist: string;
	artistKey: string;
	album: string;
	albumId?: string;
	artwork: string;
	uri: string;
	streamUrl?: string;
	artworkUrl?: string;
	duration: number;
	trackNumber: number;
	discNumber: number;
	playlistItemId?: string;
	playlistIndex?: number;
	localUri?: string;
	isDownloaded?: boolean;
	// Pre-computed for search (avoids 126k allocations per query)
	titleLower?: string;
	artistLower?: string;
	albumLower?: string;
	// When set, player UI shows podcast controls (15s skip, speed; no queue/next/prev)
	source?: 'podcast';
	/** Present when Plex returned Stream loudness fields (library / playlist fetches with stream details). */
	loudnessData?: LoudnessData;
	/** Original file's format from Plex (codec, bitrate, sample rate, bit depth, channels), when reported. */
	audioFormat?: AudioFormat;
};
