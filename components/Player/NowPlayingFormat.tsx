import { SymbolView } from 'expo-symbols';
import { useState } from 'react';
import { Pressable, type StyleProp, StyleSheet, type TextStyle, View } from 'react-native';
import { Text } from '@/components/Text';
import { useColors } from '@/hooks/useColors';
import { useNowPlayingFormat } from '@/hooks/useSignalPath';
import { qualityColor, SignalPathSheet } from './SignalPathSheet';

interface NowPlayingFormatProps {
	textStyle?: StyleProp<TextStyle>;
	uppercase?: boolean;
	tintColor?: string;
}

/**
 * Tappable format line for the current track ("FLAC · 24-bit · 96 kHz · 4,612 kbps") that opens the
 * signal path. The dot shows the engine's verdict once its readout is available.
 */
export function NowPlayingFormat({ textStyle, uppercase, tintColor = 'rgba(255, 255, 255, 0.7)' }: NowPlayingFormatProps) {
	const colors = useColors();
	const format = useNowPlayingFormat();
	const [open, setOpen] = useState(false);
	if (!format) return null;

	const label = uppercase ? format.label.toUpperCase() : format.label;
	return (
		<>
			<Pressable
				onPress={() => setOpen(true)}
				hitSlop={8}
				style={styles.row}
				accessibilityRole='button'
				accessibilityLabel={`${format.label}${format.qualityLabel ? `, ${format.qualityLabel}` : ''}. Show signal path`}
			>
				{format.live && <View style={[styles.dot, { backgroundColor: qualityColor(format.quality, colors) }]} />}
				<Text style={[styles.text, { color: tintColor }, textStyle]} numberOfLines={1}>
					{label}
				</Text>
				<SymbolView name='chevron.right' size={9} weight='semibold' tintColor={tintColor} />
			</Pressable>
			<SignalPathSheet visible={open} onClose={() => setOpen(false)} />
		</>
	);
}

const styles = StyleSheet.create({
	row: {
		flexDirection: 'row',
		alignItems: 'center',
		gap: 6,
		alignSelf: 'flex-start',
	},
	dot: {
		width: 7,
		height: 7,
		borderRadius: 3.5,
	},
	text: {
		fontSize: 12,
		fontWeight: '600',
		letterSpacing: 0.3,
		flexShrink: 1,
	},
});
