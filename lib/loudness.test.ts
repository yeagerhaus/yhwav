import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import { LOUDNESS_SNAPSHOT_FORMAT, loudnessGainDb, normalizeStoredLoudness, parsePlexLoudnessData, readStoredLoudness } from './loudness';

const media = (stream: Record<string, unknown> | Record<string, unknown>[]) => ({ Part: [{ Stream: stream }] });

describe('parsePlexLoudnessData', () => {
	test('parses all fields from a real audio stream (Deftones, 24/96 FLAC)', () => {
		const parsed = parsePlexLoudnessData(
			media({
				streamType: 2,
				gain: '-12.46',
				albumGain: '-12.46',
				loudness: '-6.06',
				lra: '5.10',
				peak: '1.067118',
				albumPeak: '1.135257',
				albumRange: '5.183176',
			}),
		);
		assert.deepEqual(parsed, {
			gain: -12.46,
			albumGain: -12.46,
			loudness: -6.06,
			lra: 5.1,
			peak: 1.067118,
			albumPeak: 1.135257,
			albumRange: 5.183176,
		});
	});

	test('missing fields stay undefined instead of becoming 0', () => {
		// Strict deepEqual also fails if lra/peak/gain exist as keys (with 0 or undefined).
		assert.deepEqual(parsePlexLoudnessData(media({ streamType: 2, loudness: -9.5 })), { loudness: -9.5 });
	});

	test('keeps a genuine 0 dB gain', () => {
		assert.equal(parsePlexLoudnessData(media({ streamType: 2, gain: '0', loudness: '-18' }))?.gain, 0);
	});

	test('finds the audio stream among others and ignores empty strings', () => {
		const parsed = parsePlexLoudnessData(media([{ streamType: 1 }, { streamType: '2', lra: '7', peak: '' }]));
		assert.deepEqual(parsed, { lra: 7 });
	});

	test('returns undefined without loudness analysis', () => {
		assert.equal(parsePlexLoudnessData(media({ streamType: 2, codec: 'flac' })), undefined);
		assert.equal(parsePlexLoudnessData({ Part: [{}] }), undefined);
		assert.equal(parsePlexLoudnessData(undefined), undefined);
	});
});

describe('normalizeStoredLoudness', () => {
	test('reads zero-filled legacy snapshots as missing', () => {
		const legacy = { loudness: -9, gain: 0, peak: 0, lra: 0, albumGain: 0, albumPeak: 0, albumRange: 0 };
		assert.deepEqual(normalizeStoredLoudness(legacy), { loudness: -9 });
	});

	test('drops a snapshot with no core fields left', () => {
		assert.equal(normalizeStoredLoudness({ loudness: 0, gain: 0, peak: 0, lra: 0, albumGain: -3 }), undefined);
		assert.equal(normalizeStoredLoudness(undefined), undefined);
	});

	test('leaves complete snapshots alone', () => {
		const full = { loudness: -6.06, gain: -12.46, peak: 1.07, lra: 5.1 };
		assert.deepEqual(normalizeStoredLoudness(full), full);
	});
});

describe('readStoredLoudness', () => {
	test('a genuine 0 dB gain in a current-format record survives a persist/load round trip', () => {
		const fresh = parsePlexLoudnessData(media({ streamType: 2, gain: '0', loudness: '-18', lra: '4' }));
		const persisted = JSON.parse(JSON.stringify({ loudnessData: fresh, loudnessFormat: LOUDNESS_SNAPSHOT_FORMAT }));
		assert.deepEqual(readStoredLoudness(persisted.loudnessData, persisted.loudnessFormat), { gain: 0, loudness: -18, lra: 4 });
	});

	test('records without a format marker are treated as legacy and cleaned', () => {
		const legacy = { loudness: -9, gain: 0, peak: 0, lra: 0, albumGain: 0, albumPeak: 0, albumRange: 0 };
		assert.deepEqual(readStoredLoudness(legacy, undefined), { loudness: -9 });
	});

	test('cleaning is idempotent, so re-marking a cleaned legacy record is safe', () => {
		const cleaned = readStoredLoudness({ loudness: -9, gain: -3, peak: 0, lra: 6 }, undefined);
		assert.deepEqual(readStoredLoudness(cleaned, LOUDNESS_SNAPSHOT_FORMAT), cleaned);
		assert.deepEqual(normalizeStoredLoudness(cleaned), cleaned);
	});
});

describe('loudnessGainDb', () => {
	test('prefers Plex gain, including exactly 0 dB', () => {
		assert.equal(loudnessGainDb({ gain: -12.46, loudness: -6.06 }), -12.46);
		assert.equal(loudnessGainDb({ gain: 0, loudness: -10 }), 0);
	});

	test('derives from loudness against -18 LUFS when gain is missing', () => {
		assert.equal(loudnessGainDb({ loudness: -10 }), -8);
	});

	test('undefined when neither is known', () => {
		assert.equal(loudnessGainDb({ lra: 5 }), undefined);
		assert.equal(loudnessGainDb(undefined), undefined);
	});
});
