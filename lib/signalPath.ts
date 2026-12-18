import { type AudioFormat, formatAudioFormat, formatSampleRate, isLosslessCodec } from '@/lib/audioFormat';
import type { NativeSignalPath } from '@/modules/yhwav-audio/src/YhwavAudioModule';

/** ok = passes audio unchanged · changed = alters samples (resampling, gain, EQ…) · warning = degrades or is missing · inactive = off/bypassed. */
export type StageStatus = 'ok' | 'changed' | 'warning' | 'inactive';

export interface SignalStage {
	key: string;
	title: string;
	detail: string;
	status: StageStatus;
	notes: string[];
}

export type SignalQuality = 'lossless' | 'resampled' | 'processed' | 'lossy' | 'unknown';

export interface SignalPathView {
	stages: SignalStage[];
	quality: SignalQuality;
	qualityLabel: string;
	/** What the engine is actually decoding (from the bytes), e.g. "FLAC · 24-bit · 96 kHz · 4,612 kbps". */
	sourceLabel?: string;
	/** Plex's codec differs from what the engine decodes (Plex transcoded the file). */
	transcoded: boolean;
}

/** Limiter reductions shallower than this (dB) don't count as processing. */
const LIMITER_ACTIVE_DB = -0.1;
const CURVE_NAMES = ['equal power', 'linear', 'logarithmic', 'S-curve'];

const sameRate = (a: number | undefined, b: number | undefined) => a == null || b == null || Math.abs(a - b) < 1;
const rate = (hz: number) => formatSampleRate(hz);
const signedDb = (db: number) => `${db > 0 ? '+' : db < 0 ? '−' : '±'}${Math.abs(db).toFixed(1)} dB`;

const SOURCE_KIND: Record<string, string> = {
	stream: 'Streamed from Plex',
	cache: 'Played from the on-device cache',
	download: 'Downloaded file',
};

function routeInfo(type: string): { label: string; lossy?: string } {
	switch (type) {
		case 'BluetoothA2DPOutput':
			return { label: 'Bluetooth', lossy: 'iOS re-encodes Bluetooth audio (AAC/SBC), so output is lossy' };
		case 'BluetoothLE':
			return { label: 'Bluetooth LE', lossy: 'Bluetooth LE audio is re-encoded (lossy)' };
		case 'BluetoothHFP':
			return { label: 'Bluetooth (hands-free)', lossy: 'Hands-free profile is low-bandwidth voice audio' };
		case 'AirPlay':
			return { label: 'AirPlay' };
		case 'Speaker':
			return { label: 'Built-in speaker' };
		case 'Headphones':
			return { label: 'Wired headphones' };
		case 'USBAudio':
			return { label: 'USB audio' };
		case 'HDMI':
			return { label: 'HDMI' };
		case 'CarAudio':
			return { label: 'CarPlay' };
		default:
			return { label: type };
	}
}

/**
 * Turn the native readout into an ordered signal path plus an overall verdict. `plex` is the track's
 * catalog format; it fills in the bitrate for streams and reveals Plex-side transcodes.
 */
export function buildSignalPath(native: NativeSignalPath | null | undefined, plex?: AudioFormat): SignalPathView | null {
	if (!native) return null;
	const stages: SignalStage[] = [];
	let resampled = false;
	let processed = false;
	let lossyOutput = false;

	const src = native.source;
	const srcCodec = src?.codec;
	const transcoded = !!(srcCodec && plex?.codec && srcCodec !== plex.codec);
	const sourceFormat: AudioFormat | undefined = src
		? {
				codec: srcCodec,
				sampleRateHz: src.sampleRate,
				bitDepth: src.bitDepth,
				channels: src.channels,
				bitrateKbps: src.bitrateKbps ?? (transcoded ? undefined : plex?.bitrateKbps),
			}
		: undefined;
	const sourceLabel = formatAudioFormat(sourceFormat);

	// 1) Source
	if (native.backend === 'podcast') {
		stages.push({ key: 'source', title: 'Source', detail: 'Podcast stream (system player)', status: 'ok', notes: [] });
	} else if (src) {
		const notes = [SOURCE_KIND[src.kind] ?? src.kind];
		if (src.channels) notes.push(src.channels === 1 ? 'Mono' : src.channels === 2 ? 'Stereo' : `${src.channels} channels`);
		if (transcoded) notes.push(`Plex sent ${srcCodec} instead of the library's ${plex?.codec}`);
		if (plex?.bitDepth && src.bitDepth && plex.bitDepth !== src.bitDepth) notes.push(`Plex reports ${plex.bitDepth}-bit`);
		stages.push({
			key: 'source',
			title: 'Source',
			detail: sourceLabel ?? 'Unknown format',
			status: transcoded || (srcCodec != null && !isLosslessCodec(srcCodec)) ? 'warning' : 'ok',
			notes,
		});
	} else {
		stages.push({ key: 'source', title: 'Source', detail: 'Nothing loaded', status: 'inactive', notes: [] });
	}

	if (native.backend !== 'podcast') {
		// 2) Decoder (a stream is decoded straight to the graph rate; files decode at their own rate)
		const dec = native.decoderSampleRate;
		if (dec != null) {
			const conv = !sameRate(src?.sampleRate, dec);
			resampled ||= conv;
			stages.push({
				key: 'decoder',
				title: 'Decoder',
				detail: conv && src?.sampleRate ? `Resampled ${rate(src.sampleRate)} → ${rate(dec)}` : `32-bit float · ${rate(dec)}`,
				status: conv ? 'changed' : 'ok',
				notes: conv ? ['Sample-rate conversion in the stream decoder'] : [],
			});
		}

		// 3) Player deck
		const deck = native.deckSampleRate;
		if (deck != null) {
			const conv = !sameRate(dec, deck);
			resampled ||= conv;
			stages.push({
				key: 'deck',
				title: 'Player',
				detail: conv && dec ? `Resampled ${rate(dec)} → ${rate(deck)}` : rate(deck),
				status: conv ? 'changed' : 'ok',
				notes: conv ? ['The engine is still at the previous track’s rate; the player node converts'] : [],
			});
		}

		// 4) Mixer / crossfade
		const xf = native.crossfade;
		const mixerConv = !sameRate(deck, native.mixerSampleRate);
		resampled ||= mixerConv;
		stages.push({
			key: 'mixer',
			title: 'Mixer',
			detail: xf?.inProgress
				? 'Crossfading now'
				: xf?.enabled
					? `Sweet Fades on · ${CURVE_NAMES[xf.curve] ?? 'custom'}`
					: 'Sweet Fades off',
			status: mixerConv ? 'changed' : xf?.inProgress ? 'changed' : xf?.enabled ? 'ok' : 'inactive',
			notes: [
				...(native.mixerSampleRate ? [rate(native.mixerSampleRate)] : []),
				...(mixerConv && deck && native.mixerSampleRate ? [`Resampled ${rate(deck)} → ${rate(native.mixerSampleRate)}`] : []),
				...(xf?.enabled ? [xf.nextPrepared ? 'Next track ready' : 'Next track not ready yet'] : []),
				...(xf?.enabled && xf.lowpassTail ? ['Lowpass tail on'] : []),
			],
		});

		// 5) Speed
		const tp = native.timePitch;
		if (tp) {
			const stretched = !tp.bypassed;
			processed ||= stretched;
			stages.push({
				key: 'speed',
				title: 'Speed',
				detail: tp.bypassed ? 'Bypassed (1×)' : `Time-stretched ${tp.rate.toFixed(2)}×`,
				status: tp.bypassed ? 'inactive' : 'changed',
				notes: [],
			});
		}

		// 6) DSP
		const dsp = native.dsp;
		if (native.dspUnitPresent === false) {
			stages.push({
				key: 'dsp',
				title: 'DSP',
				detail: 'DSP unit missing',
				status: 'warning',
				notes: ['No EQ, normalization or limiter: overlaps can clip'],
			});
		} else if (dsp) {
			const notes: string[] = [];
			let active = false;
			if (dsp.eqEnabled) {
				notes.push(`EQ on (${dsp.eqBandCount} bands)`);
				active = true;
			}
			if (Math.abs(dsp.outputGainDb) >= 0.05) {
				notes.push(`Output gain ${signedDb(dsp.outputGainDb)}`);
				active = true;
			}
			if (dsp.normalizationEnabled) {
				if (dsp.trackGainDb != null) {
					notes.push(`Normalization ${signedDb(dsp.trackGainDb)}`);
					if (Math.abs(dsp.trackGainDb) >= 0.05) active = true;
				} else {
					notes.push('Normalization on, but this track has no loudness data');
				}
			}
			if (dsp.monoEnabled) {
				notes.push('Mono');
				active = true;
			}
			const limiting = dsp.limiterPeakReductionDb <= LIMITER_ACTIVE_DB;
			notes.push(
				`Limiter ${signedDb(dsp.limiterCeilingDb).replace(' dB', ' dBFS')} ceiling · ${
					limiting ? `reducing ${signedDb(dsp.limiterPeakReductionDb)}` : 'idle'
				}`,
			);
			active ||= limiting;
			processed ||= active;
			stages.push({
				key: 'dsp',
				title: 'DSP',
				detail: active ? 'Processing' : 'Transparent',
				status: active ? 'changed' : 'ok',
				notes,
			});
		}
	}

	// 7) Output
	const out = native.output;
	if (out) {
		const route = out.routes[0];
		const info = route ? routeInfo(route.type) : undefined;
		const notes: string[] = [];
		const outConv = native.backend !== 'podcast' && !sameRate(native.outputMixerSampleRate ?? native.mixerSampleRate, out.sampleRate);
		resampled ||= outConv;
		if (outConv && native.outputMixerSampleRate)
			notes.push(`Resampled ${rate(native.outputMixerSampleRate)} → ${rate(out.sampleRate)}`);
		if (native.volume != null && native.volume < 0.999) {
			notes.push(`Digital volume ${Math.round(native.volume * 100)}%`);
			processed = true;
		}
		if (info?.lossy) {
			notes.push(info.lossy);
			lossyOutput = true;
		}
		notes.push(`I/O buffer ${out.ioBufferMs.toFixed(1)} ms`);
		stages.push({
			key: 'output',
			title: 'Output',
			detail: `${route ? route.name || info?.label : 'No output'} · ${rate(out.sampleRate)}`,
			status: info?.lossy ? 'warning' : outConv ? 'changed' : 'ok',
			notes: route && info && route.name !== info.label ? [info.label, ...notes] : notes,
		});
	}

	let quality: SignalQuality;
	let qualityLabel: string;
	if (srcCodec && !isLosslessCodec(srcCodec)) {
		quality = 'lossy';
		qualityLabel = transcoded ? 'Lossy · transcoded by Plex' : 'Lossy source';
	} else if (lossyOutput) {
		quality = 'lossy';
		qualityLabel = 'Lossy output (Bluetooth)';
	} else if (!srcCodec) {
		quality = 'unknown';
		qualityLabel = native.backend === 'podcast' ? 'Podcast' : 'Unknown source';
	} else if (resampled) {
		quality = 'resampled';
		qualityLabel = 'Lossless · resampled';
	} else if (processed) {
		quality = 'processed';
		qualityLabel = 'Lossless · processed';
	} else {
		quality = 'lossless';
		qualityLabel = 'Lossless · no resampling or processing';
	}

	return { stages, quality, qualityLabel, sourceLabel, transcoded };
}
