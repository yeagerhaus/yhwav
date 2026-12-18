import { useEffect, useMemo, useState } from 'react';
import { Modal, Pressable, ScrollView, StyleSheet, View } from 'react-native';
import { Div } from '@/components/Div';
import { Text } from '@/components/Text';
import { useAudioStore } from '@/hooks/useAudioStore';
import { useColors } from '@/hooks/useColors';
import { useSignalPath } from '@/hooks/useSignalPath';
import { formatAudioFormat } from '@/lib/audioFormat';
import { buildSignalPath, type SignalQuality, type StageStatus } from '@/lib/signalPath';

const AMBER = '#f5a623';

/** Shared with the format line so its dot matches the sheet's verdict. */
export function qualityColor(quality: SignalQuality | undefined, colors: { success: string; danger: string; textMuted: string }): string {
	switch (quality) {
		case 'lossless':
			return colors.success;
		case 'resampled':
		case 'processed':
			return AMBER;
		case 'lossy':
			return colors.danger;
		default:
			return colors.textMuted;
	}
}

interface SignalPathSheetProps {
	visible: boolean;
	onClose: () => void;
}

export function SignalPathSheet({ visible, onClose }: SignalPathSheetProps) {
	const colors = useColors();
	const currentSong = useAudioStore((s) => s.currentSong);
	const native = useSignalPath({ enabled: visible, intervalMs: 1000, resetMeters: true });

	// Deepest limiter reduction since the sheet opened (each read only covers the last second).
	const [deepestReductionDb, setDeepestReductionDb] = useState(0);
	// Reset whenever the sheet opens or the track changes.
	useEffect(() => setDeepestReductionDb(0), [visible, currentSong?.id]);
	useEffect(() => {
		const r = native?.dsp?.limiterPeakReductionDb;
		if (r != null && r < 0) setDeepestReductionDb((d) => Math.min(d, r));
	}, [native]);

	const matches = native != null && (native.backend === 'podcast' || native.trackId === currentSong?.id);
	const view = useMemo(() => (matches ? buildSignalPath(native, currentSong?.audioFormat) : null), [matches, native, currentSong]);
	const catalogLabel = formatAudioFormat(currentSong?.audioFormat);

	const statusColor = (s: StageStatus) =>
		s === 'ok' ? colors.success : s === 'changed' ? AMBER : s === 'warning' ? colors.danger : colors.textMuted;

	return (
		<Modal visible={visible} animationType='slide' presentationStyle='pageSheet' onRequestClose={onClose}>
			<Div style={[styles.root, { backgroundColor: colors.background }]}>
				<Div transparent style={styles.header}>
					<Text type='h3'>Signal path</Text>
					<Pressable onPress={onClose} hitSlop={12} accessibilityRole='button'>
						<Text type='body' style={{ color: colors.link, fontWeight: '600' }}>
							Done
						</Text>
					</Pressable>
				</Div>

				<ScrollView contentContainerStyle={styles.scroll}>
					{currentSong ? (
						<Text type='bodySM' colorVariant='muted' numberOfLines={1} style={styles.track}>
							{currentSong.title} — {currentSong.artist}
						</Text>
					) : null}

					{view ? (
						<>
							<View style={[styles.pill, { backgroundColor: `${qualityColor(view.quality, colors)}26` }]}>
								<View style={[styles.pillDot, { backgroundColor: qualityColor(view.quality, colors) }]} />
								<Text type='bodySM' style={{ color: colors.text, fontWeight: '600' }}>
									{view.qualityLabel}
								</Text>
							</View>

							{view.stages.map((stage, i) => {
								const last = i === view.stages.length - 1;
								const notes =
									stage.key === 'dsp' && deepestReductionDb <= -0.1
										? [
												...stage.notes,
												`Deepest limiter reduction since opened: −${Math.abs(deepestReductionDb).toFixed(1)} dB`,
											]
										: stage.notes;
								return (
									<View key={stage.key} style={styles.stageRow}>
										<View style={styles.rail}>
											<View style={[styles.dot, { backgroundColor: statusColor(stage.status) }]} />
											{!last && <View style={[styles.line, { backgroundColor: colors.surfaceTertiary }]} />}
										</View>
										<View style={styles.stageBody}>
											<Text type='label' colorVariant='muted' style={styles.stageTitle}>
												{stage.title.toUpperCase()}
											</Text>
											<Text
												type='body'
												style={{ color: stage.status === 'inactive' ? colors.textMuted : colors.text }}
											>
												{stage.detail}
											</Text>
											{notes.map((note) => (
												<Text key={note} type='bodyXS' colorVariant='muted' style={styles.note}>
													{note}
												</Text>
											))}
										</View>
									</View>
								);
							})}
						</>
					) : (
						<Text type='bodySM' colorVariant='muted' style={styles.empty}>
							{currentSong ? 'Waiting for the audio engine…' : 'Nothing is playing.'}
						</Text>
					)}

					{catalogLabel ? (
						<View style={[styles.catalog, { borderTopColor: colors.surfaceTertiary }]}>
							<Text type='label' colorVariant='muted' style={styles.stageTitle}>
								LIBRARY (PLEX)
							</Text>
							<Text type='bodySM'>{catalogLabel}</Text>
						</View>
					) : null}
				</ScrollView>
			</Div>
		</Modal>
	);
}

const styles = StyleSheet.create({
	root: {
		flex: 1,
	},
	header: {
		flexDirection: 'row',
		alignItems: 'center',
		justifyContent: 'space-between',
		paddingHorizontal: 20,
		paddingTop: 20,
		paddingBottom: 8,
	},
	scroll: {
		paddingHorizontal: 20,
		paddingBottom: 40,
	},
	track: {
		marginBottom: 14,
	},
	pill: {
		flexDirection: 'row',
		alignItems: 'center',
		alignSelf: 'flex-start',
		gap: 8,
		paddingHorizontal: 12,
		paddingVertical: 6,
		borderRadius: 100,
		marginBottom: 20,
	},
	pillDot: {
		width: 8,
		height: 8,
		borderRadius: 4,
	},
	stageRow: {
		flexDirection: 'row',
	},
	rail: {
		width: 20,
		alignItems: 'center',
	},
	dot: {
		width: 10,
		height: 10,
		borderRadius: 5,
		marginTop: 5,
	},
	line: {
		width: 2,
		flex: 1,
		marginVertical: 4,
	},
	stageBody: {
		flex: 1,
		paddingLeft: 10,
		paddingBottom: 18,
	},
	stageTitle: {
		letterSpacing: 1,
		marginBottom: 2,
	},
	note: {
		marginTop: 2,
	},
	empty: {
		marginTop: 12,
	},
	catalog: {
		marginTop: 8,
		paddingTop: 14,
		borderTopWidth: StyleSheet.hairlineWidth,
	},
});
