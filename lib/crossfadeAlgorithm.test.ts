import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import { computeCrossfadeDuration, computeIncomingLoudnessTrim } from './crossfadeAlgorithm';

const config = { defaultDuration: 4, minDuration: 1, maxDuration: 12 };

describe('computeCrossfadeDuration', () => {
	test('falls back to the default without LRA on both tracks', () => {
		assert.equal(computeCrossfadeDuration(undefined, { lra: 5 }, config), 4);
		assert.equal(computeCrossfadeDuration({ lra: 5 }, { loudness: -9, peak: 0.9 }, config), 4);
	});

	test('a missing peak or loudness does not trigger the bump factors', () => {
		// avg LRA 5 → 1 + 5/20 * 11 = 3.75 s, no peak bump, no loudness-gap stretch.
		assert.equal(computeCrossfadeDuration({ lra: 5 }, { lra: 5 }, config), 3.75);
	});

	test('applies peak and loudness-gap factors when known', () => {
		const out = { lra: 5, peak: 0.5, loudness: -14 };
		const inc = { lra: 5, loudness: -6 };
		// 3.75 * 1.3 (peak < 0.7) * (1 + 8/20) = 6.825
		assert.ok(Math.abs(computeCrossfadeDuration(out, inc, config) - 6.825) < 1e-9);
	});

	test('clamps to the configured range', () => {
		assert.equal(computeCrossfadeDuration({ lra: 40, peak: 0.1, loudness: -30 }, { lra: 40, loudness: -5 }, config), 12);
		assert.equal(computeCrossfadeDuration({ lra: 0.1 }, { lra: 0.1 }, config) >= 1, true);
	});
});

describe('computeIncomingLoudnessTrim', () => {
	test('1 when either loudness is missing', () => {
		assert.equal(computeIncomingLoudnessTrim({ gain: -3 }, { loudness: -9 }), 1);
		assert.equal(computeIncomingLoudnessTrim(undefined, { loudness: -9 }), 1);
	});

	test('trims a louder incoming track down to the outgoing level', () => {
		assert.ok(Math.abs(computeIncomingLoudnessTrim({ loudness: -12 }, { loudness: -6 }) - 10 ** (-6 / 20)) < 1e-12);
	});
});
