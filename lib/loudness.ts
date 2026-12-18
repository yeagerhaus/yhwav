import type { LoudnessData } from '@/types/song';

const num = (v: unknown): number | undefined => {
	if (v == null || v === '') return undefined;
	const x = typeof v === 'string' ? Number.parseFloat(v) : Number(v);
	return Number.isFinite(x) ? x : undefined;
};

/**
 * Loudness fields from a Plex `Media` element's audio Stream (Media → Part[0] → Stream). Fields Plex
 * didn't report stay undefined. Returns undefined when the stream carries no loudness analysis at all.
 */
export function parsePlexLoudnessData(media: any): LoudnessData | undefined {
	const part = media?.Part?.[0];
	const raw = part?.Stream;
	if (raw == null) return undefined;
	const streams = Array.isArray(raw) ? raw : [raw];
	const audio = streams.find(
		(s: any) =>
			s &&
			(s.streamType === 2 || s.streamType === '2' || (s.loudness != null && s.loudness !== '') || (s.lra != null && s.lra !== '')),
	);
	if (!audio) return undefined;

	const fields: LoudnessData = {
		loudness: num(audio.loudness),
		gain: num(audio.gain),
		peak: num(audio.peak),
		lra: num(audio.lra),
		albumGain: num(audio.albumGain),
		albumPeak: num(audio.albumPeak),
		albumRange: num(audio.albumRange),
	};
	if (fields.loudness == null && fields.gain == null && fields.peak == null && fields.lra == null) {
		return undefined;
	}
	// Drop undefined keys so persisted snapshots (downloads store) stay compact.
	const out: LoudnessData = {};
	for (const [k, v] of Object.entries(fields) as [keyof LoudnessData, number | undefined][]) {
		if (v != null) out[k] = v;
	}
	return out;
}

/**
 * Format marker stored next to persisted loudness snapshots. 2 = missing fields are omitted and 0 is a
 * real value. Records without a marker are legacy (missing fields were stored as 0).
 */
export const LOUDNESS_SNAPSHOT_FORMAT = 2;

/** Read a persisted snapshot according to its format marker (see {@link LOUDNESS_SNAPSHOT_FORMAT}). */
export function readStoredLoudness(stored: LoudnessData | undefined, format: number | undefined): LoudnessData | undefined {
	if (format === LOUDNESS_SNAPSHOT_FORMAT) return stored;
	return normalizeStoredLoudness(stored);
}

/**
 * Legacy snapshots (no format marker) stored missing fields as 0. Exact zeros are not plausible analysis
 * results (0 LUFS, 0 peak, 0 LU range), so read them back as missing. A genuine 0.00 dB gain in a legacy
 * record is also dropped; `loudnessGainDb` then derives the gain from loudness, within about half a dB of
 * Plex's value. Never applied to records marked with the current format.
 */
export function normalizeStoredLoudness(stored: LoudnessData | undefined): LoudnessData | undefined {
	if (!stored) return undefined;
	const out: LoudnessData = {};
	for (const [k, v] of Object.entries(stored) as [keyof LoudnessData, unknown][]) {
		if (typeof v === 'number' && Number.isFinite(v) && v !== 0) out[k] = v;
	}
	if (out.loudness == null && out.gain == null && out.peak == null && out.lra == null) return undefined;
	return out;
}

/** Reference level for deriving a gain from integrated loudness when Plex has no `gain`. */
export const NORMALIZATION_REFERENCE_LUFS = -18;

/**
 * ReplayGain-style track gain in dB: Plex's analyzed `gain` when present (0 dB included), otherwise
 * derived from integrated loudness against {@link NORMALIZATION_REFERENCE_LUFS}.
 */
export function loudnessGainDb(loudness: LoudnessData | undefined): number | undefined {
	if (!loudness) return undefined;
	if (loudness.gain != null) return loudness.gain;
	if (loudness.loudness != null) return NORMALIZATION_REFERENCE_LUFS - loudness.loudness;
	return undefined;
}
