import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import { codecDisplayName, formatAudioFormat, formatSampleRate, parsePlexAudioFormat, summarizeAlbumFormat } from './audioFormat';

const media = (stream: Record<string, unknown> | undefined, extra: Record<string, unknown> = {}) => ({
	...extra,
	Part: [{ container: 'flac', ...(stream ? { Stream: [{ streamType: 1 }, stream] } : {}) }],
});

describe('parsePlexAudioFormat', () => {
	test('reads the audio stream of a 24/96 FLAC', () => {
		const parsed = parsePlexAudioFormat(
			media({ streamType: 2, codec: 'flac', bitrate: '4612', samplingRate: '96000', bitDepth: '24', channels: '2' }),
		);
		assert.deepEqual(parsed, { codec: 'FLAC', container: 'flac', bitrateKbps: 4612, sampleRateHz: 96000, bitDepth: 24, channels: 2 });
	});

	test('falls back to Media-level fields when the stream lacks them', () => {
		const parsed = parsePlexAudioFormat({ audioCodec: 'mp3', bitrate: 320, audioChannels: 2, container: 'mp3', Part: [{}] });
		assert.deepEqual(parsed, { codec: 'MP3', container: 'mp3', bitrateKbps: 320, channels: 2 });
	});

	test('undefined when nothing is reported', () => {
		assert.equal(parsePlexAudioFormat({ Part: [{ Stream: [{ streamType: 2 }] }] }), undefined);
		assert.equal(parsePlexAudioFormat(undefined), undefined);
	});
});

describe('labels', () => {
	test('codec names', () => {
		assert.equal(codecDisplayName('flac'), 'FLAC');
		assert.equal(codecDisplayName('pcm_s24le'), 'PCM');
		assert.equal(codecDisplayName('xyz'), 'XYZ');
	});

	test('sample rates', () => {
		assert.equal(formatSampleRate(44100), '44.1 kHz');
		assert.equal(formatSampleRate(96000), '96 kHz');
		assert.equal(formatSampleRate(352800), '352.8 kHz');
	});

	test('lossless shows bit depth, lossy does not', () => {
		assert.equal(
			formatAudioFormat({ codec: 'FLAC', bitDepth: 24, sampleRateHz: 96000, bitrateKbps: 4612.4 }),
			'FLAC · 24-bit · 96 kHz · 4,612 kbps',
		);
		assert.equal(formatAudioFormat({ codec: 'MP3', bitDepth: 16, sampleRateHz: 44100, bitrateKbps: 320 }), 'MP3 · 44.1 kHz · 320 kbps');
		assert.equal(formatAudioFormat({ codec: 'FLAC', bitrateKbps: 900 }, { bitrate: false }), 'FLAC');
		assert.equal(formatAudioFormat({}), undefined);
	});
});

describe('summarizeAlbumFormat', () => {
	test('uniform album', () => {
		const f = { codec: 'FLAC', bitDepth: 24, sampleRateHz: 96000 };
		assert.equal(summarizeAlbumFormat([f, f, undefined]), 'FLAC · 24-bit · 96 kHz');
	});

	test('mixed depth and rate become ranges', () => {
		assert.equal(
			summarizeAlbumFormat([
				{ codec: 'FLAC', bitDepth: 16, sampleRateHz: 44100 },
				{ codec: 'FLAC', bitDepth: 24, sampleRateHz: 96000 },
			]),
			'FLAC · 16–24-bit · 44.1–96 kHz',
		);
	});

	test('mixed codecs list both and drop bit depth', () => {
		assert.equal(
			summarizeAlbumFormat([
				{ codec: 'FLAC', bitDepth: 16, sampleRateHz: 44100 },
				{ codec: 'MP3', sampleRateHz: 44100 },
			]),
			'FLAC, MP3 · 44.1 kHz',
		);
	});

	test('undefined without data', () => {
		assert.equal(summarizeAlbumFormat([undefined, undefined]), undefined);
	});
});
