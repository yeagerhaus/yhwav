/**
 * Audio format of a track's original file, as reported by Plex (Media + its audio Stream). Each field
 * is undefined when Plex didn't report it.
 */
export type AudioFormat = {
	/** Display codec, e.g. "FLAC", "MP3", "AAC", "ALAC". */
	codec?: string;
	/** Container, e.g. "flac", "mp3", "mp4". */
	container?: string;
	bitrateKbps?: number;
	sampleRateHz?: number;
	bitDepth?: number;
	channels?: number;
};

const CODEC_NAMES: Record<string, string> = {
	flac: 'FLAC',
	alac: 'ALAC',
	mp3: 'MP3',
	mp2: 'MP2',
	aac: 'AAC',
	'he-aac': 'HE-AAC',
	vorbis: 'Vorbis',
	opus: 'Opus',
	wav: 'WAV',
	pcm: 'PCM',
	aiff: 'AIFF',
	ac3: 'AC-3',
	eac3: 'E-AC-3',
	dca: 'DTS',
	dts: 'DTS',
	wmav2: 'WMA',
	wmapro: 'WMA Pro',
	ape: "Monkey's Audio",
	wavpack: 'WavPack',
	dsd: 'DSD',
};

const LOSSLESS = new Set(['FLAC', 'ALAC', 'WAV', 'PCM', 'AIFF', "Monkey's Audio", 'WavPack', 'DSD']);

/** Display name for a Plex codec string ("flac" → "FLAC"); unknown codecs are upper-cased. */
export function codecDisplayName(raw: string): string {
	const key = raw.trim().toLowerCase();
	if (key.startsWith('pcm')) return 'PCM';
	return CODEC_NAMES[key] ?? raw.trim().toUpperCase();
}

export function isLosslessCodec(codec: string | undefined): boolean {
	return codec != null && LOSSLESS.has(codec);
}

const num = (v: unknown): number | undefined => {
	if (v == null || v === '') return undefined;
	const x = typeof v === 'string' ? Number.parseFloat(v) : Number(v);
	return Number.isFinite(x) && x > 0 ? x : undefined;
};

const str = (v: unknown): string | undefined => (typeof v === 'string' && v.trim() !== '' ? v : undefined);

/**
 * Format fields from a Plex `Media` element: the audio Stream (Part[0] → Stream with streamType 2) wins,
 * with Media-level `audioCodec` / `bitrate` / `audioChannels` / `container` as fallbacks. Returns
 * undefined when nothing useful is present.
 */
export function parsePlexAudioFormat(media: any): AudioFormat | undefined {
	if (!media || typeof media !== 'object') return undefined;
	const part = media.Part?.[0];
	const rawStreams = part?.Stream;
	const streams: any[] = rawStreams == null ? [] : Array.isArray(rawStreams) ? rawStreams : [rawStreams];
	const audio = streams.find((s) => s && (s.streamType === 2 || s.streamType === '2'));

	const codecRaw = str(audio?.codec) ?? str(media.audioCodec);
	const fields: AudioFormat = {
		codec: codecRaw ? codecDisplayName(codecRaw) : undefined,
		container: str(part?.container) ?? str(media.container),
		bitrateKbps: num(audio?.bitrate) ?? num(media.bitrate),
		sampleRateHz: num(audio?.samplingRate),
		bitDepth: num(audio?.bitDepth),
		channels: num(audio?.channels) ?? num(media.audioChannels),
	};
	const out: AudioFormat = {};
	for (const [k, v] of Object.entries(fields) as [keyof AudioFormat, never][]) {
		if (v != null) out[k] = v;
	}
	return Object.keys(out).length > 0 ? out : undefined;
}

/** "44.1 kHz", "96 kHz", "352.8 kHz". */
export function formatSampleRate(hz: number): string {
	const khz = hz / 1000;
	return `${Number.isInteger(khz) ? khz : Number.parseFloat(khz.toFixed(1))} kHz`;
}

function formatKbps(kbps: number): string {
	return `${Math.round(kbps).toLocaleString('en-US')} kbps`;
}

/**
 * One-line label, e.g. "FLAC · 24-bit · 96 kHz · 4,612 kbps" or "MP3 · 44.1 kHz · 320 kbps". Bit depth is
 * shown for lossless codecs only (it isn't meaningful for lossy ones). Undefined when there's nothing to show.
 */
export function formatAudioFormat(format: AudioFormat | undefined, options: { bitrate?: boolean } = {}): string | undefined {
	if (!format) return undefined;
	const parts: string[] = [];
	if (format.codec) parts.push(format.codec);
	if (format.bitDepth && (format.codec == null || isLosslessCodec(format.codec))) parts.push(`${format.bitDepth}-bit`);
	if (format.sampleRateHz) parts.push(formatSampleRate(format.sampleRateHz));
	if (options.bitrate !== false && format.bitrateKbps) parts.push(formatKbps(format.bitrateKbps));
	return parts.length > 0 ? parts.join(' · ') : undefined;
}

function range(values: number[], fmt: (v: number) => string, joiner = '–'): string | undefined {
	if (values.length === 0) return undefined;
	const lo = Math.min(...values);
	const hi = Math.max(...values);
	return lo === hi ? fmt(lo) : `${fmt(lo).replace(/ kHz$/, '')}${joiner}${fmt(hi)}`;
}

/**
 * Album-level summary from its tracks' formats: "FLAC · 24-bit · 96 kHz" when uniform, ranges when the
 * tracks differ ("FLAC · 16–24-bit · 44.1–96 kHz"), and a codec list for mixed albums ("FLAC, MP3 · …").
 */
export function summarizeAlbumFormat(formats: (AudioFormat | undefined)[]): string | undefined {
	const known = formats.filter((f): f is AudioFormat => f != null);
	if (known.length === 0) return undefined;

	const codecs = [...new Set(known.map((f) => f.codec).filter((c): c is string => !!c))];
	const losslessOnly = codecs.length > 0 && codecs.every(isLosslessCodec);
	const depths = [...new Set(known.map((f) => f.bitDepth).filter((d): d is number => !!d))];
	const rates = [...new Set(known.map((f) => f.sampleRateHz).filter((r): r is number => !!r))];

	const parts: string[] = [];
	if (codecs.length > 0) parts.push(codecs.join(', '));
	if (losslessOnly) {
		const depth = range(depths, (d) => `${d}`);
		if (depth) parts.push(`${depth}-bit`);
	}
	const rate = range(rates, formatSampleRate);
	if (rate) parts.push(rate);
	return parts.length > 0 ? parts.join(' · ') : undefined;
}
