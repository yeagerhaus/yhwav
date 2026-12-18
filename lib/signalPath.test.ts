import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import type { NativeSignalPath } from '@/modules/yhwav-audio/src/YhwavAudioModule';
import { buildSignalPath } from './signalPath';

const dsp = {
	eqEnabled: false,
	eqBandCount: 10,
	outputGainDb: 0,
	normalizationEnabled: false,
	monoEnabled: false,
	limiterCeilingDb: -0.2,
	limiterLookaheadMs: 1.5,
	limiterPeakReductionDb: 0,
};

/** A downloaded 24/96 FLAC played straight through on a 96 kHz engine into a 96 kHz USB DAC. */
const clean = (over: Partial<NativeSignalPath> = {}): NativeSignalPath => ({
	backend: 'engine',
	engineRunning: true,
	isPlaying: true,
	volume: 1,
	trackId: '1',
	source: { kind: 'download', codec: 'FLAC', sampleRate: 96000, channels: 2, bitDepth: 24, bitrateKbps: 4612 },
	decoderSampleRate: 96000,
	deckSampleRate: 96000,
	mixerSampleRate: 96000,
	outputMixerSampleRate: 96000,
	dspUnitPresent: true,
	timePitch: { rate: 1, bypassed: true },
	crossfade: { enabled: true, inProgress: false, curve: 0, lowpassTail: false, nextPrepared: true },
	dsp,
	output: { sampleRate: 96000, ioBufferMs: 10.7, routes: [{ name: 'USB DAC', type: 'USBAudio' }] },
	...over,
});

const stage = (v: ReturnType<typeof buildSignalPath>, key: string) => v?.stages.find((s) => s.key === key);

describe('buildSignalPath', () => {
	test('null without native data', () => {
		assert.equal(buildSignalPath(null), null);
	});

	test('untouched lossless chain', () => {
		const v = buildSignalPath(clean(), { codec: 'FLAC', bitDepth: 24, sampleRateHz: 96000, bitrateKbps: 4600 });
		assert.equal(v?.quality, 'lossless');
		assert.equal(v?.sourceLabel, 'FLAC · 24-bit · 96 kHz · 4,612 kbps');
		assert.equal(v?.transcoded, false);
		assert.deepEqual(
			v?.stages.map((s) => s.key),
			['source', 'decoder', 'deck', 'mixer', 'speed', 'dsp', 'output'],
		);
		assert.ok(v?.stages.every((s) => s.status === 'ok' || s.status === 'inactive'));
	});

	test('streamed 24/96 on a 48 kHz device: the decoder resamples', () => {
		const v = buildSignalPath(
			clean({
				source: { kind: 'stream', codec: 'FLAC', sampleRate: 96000, channels: 2, bitDepth: 24 },
				decoderSampleRate: 48000,
				deckSampleRate: 48000,
				mixerSampleRate: 48000,
				outputMixerSampleRate: 48000,
				output: { sampleRate: 48000, ioBufferMs: 10.7, routes: [{ name: 'Speaker', type: 'Speaker' }] },
			}),
			{ codec: 'FLAC', bitrateKbps: 4612 },
		);
		assert.equal(v?.quality, 'resampled');
		assert.equal(stage(v, 'decoder')?.detail, 'Resampled 96 kHz → 48 kHz');
		assert.equal(stage(v, 'decoder')?.status, 'changed');
		// Streams have no native bitrate; the Plex bitrate fills in when the codec matches.
		assert.equal(v?.sourceLabel, 'FLAC · 24-bit · 96 kHz · 4,612 kbps');
	});

	test('a 44.1 kHz file crossfaded in on a 48 kHz engine: the player node resamples', () => {
		const v = buildSignalPath(
			clean({
				source: { kind: 'cache', codec: 'FLAC', sampleRate: 44100, channels: 2, bitDepth: 16 },
				decoderSampleRate: 44100,
				deckSampleRate: 48000,
				mixerSampleRate: 48000,
				outputMixerSampleRate: 48000,
				output: { sampleRate: 48000, ioBufferMs: 10.7, routes: [{ name: 'Speaker', type: 'Speaker' }] },
			}),
		);
		assert.equal(stage(v, 'deck')?.detail, 'Resampled 44.1 kHz → 48 kHz');
		assert.equal(stage(v, 'decoder')?.status, 'ok');
		assert.equal(v?.quality, 'resampled');
	});

	test('engine rate differs from the hardware: output resamples', () => {
		const v = buildSignalPath(clean({ output: { sampleRate: 48000, ioBufferMs: 5, routes: [{ name: 'USB DAC', type: 'USBAudio' }] } }));
		assert.equal(stage(v, 'output')?.status, 'changed');
		assert.ok(stage(v, 'output')?.notes.includes('Resampled 96 kHz → 48 kHz'));
		assert.equal(v?.quality, 'resampled');
	});

	test('Plex transcode is flagged from the decoded bytes, not the URL', () => {
		const v = buildSignalPath(
			clean({ source: { kind: 'cache', codec: 'MP3', sampleRate: 44100, channels: 2, bitrateKbps: 128 }, decoderSampleRate: 44100 }),
			{ codec: 'FLAC', bitrateKbps: 900 },
		);
		assert.equal(v?.transcoded, true);
		assert.equal(v?.quality, 'lossy');
		assert.equal(v?.qualityLabel, 'Lossy · transcoded by Plex');
		assert.equal(stage(v, 'source')?.status, 'warning');
		assert.equal(v?.sourceLabel, 'MP3 · 44.1 kHz · 128 kbps');
	});

	test('DSP that alters samples marks the chain processed', () => {
		const v = buildSignalPath(
			clean({ dsp: { ...dsp, normalizationEnabled: true, trackGainDb: -12.46, limiterPeakReductionDb: -1.3 } }),
		);
		assert.equal(v?.quality, 'processed');
		const d = stage(v, 'dsp');
		assert.equal(d?.status, 'changed');
		assert.ok(d?.notes.includes('Normalization −12.5 dB'));
		assert.ok(d?.notes.some((n) => n.includes('reducing −1.3 dB')));
	});

	test('normalization without loudness data is called out but is not processing', () => {
		const v = buildSignalPath(clean({ dsp: { ...dsp, normalizationEnabled: true } }));
		assert.equal(v?.quality, 'lossless');
		assert.ok(stage(v, 'dsp')?.notes.some((n) => n.includes('no loudness data')));
	});

	test('time-stretching and digital volume count as processing', () => {
		assert.equal(buildSignalPath(clean({ timePitch: { rate: 1.25, bypassed: false } }))?.quality, 'processed');
		assert.equal(buildSignalPath(clean({ volume: 0.8 }))?.quality, 'processed');
	});

	test('a missing DSP unit is a warning', () => {
		const v = buildSignalPath(clean({ dspUnitPresent: false }));
		assert.equal(stage(v, 'dsp')?.status, 'warning');
	});

	test('Bluetooth output is lossy even from a lossless source', () => {
		const v = buildSignalPath(
			clean({ output: { sampleRate: 96000, ioBufferMs: 10, routes: [{ name: 'AirPods Pro', type: 'BluetoothA2DPOutput' }] } }),
		);
		assert.equal(v?.quality, 'lossy');
		assert.equal(v?.qualityLabel, 'Lossy output (Bluetooth)');
		assert.equal(stage(v, 'output')?.detail, 'AirPods Pro · 96 kHz');
		assert.equal(stage(v, 'output')?.status, 'warning');
	});

	test('podcast backend shows only source and output', () => {
		const v = buildSignalPath({
			backend: 'podcast',
			output: { sampleRate: 48000, ioBufferMs: 10, routes: [{ name: 'Speaker', type: 'Speaker' }] },
		});
		assert.deepEqual(
			v?.stages.map((s) => s.key),
			['source', 'output'],
		);
		assert.equal(v?.quality, 'unknown');
	});
});
