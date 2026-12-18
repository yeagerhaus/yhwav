import { Platform } from 'react-native';
import YhwavAudioModule from './YhwavAudioModule';

export const isAvailable = (): boolean => {
	return Platform.OS === 'ios' && YhwavAudioModule != null;
};

export {
	type CrossfadeConfig,
	default as YhwavAudioModule,
	type NativeSignalPath,
	type PlaybackState,
	type Track,
} from './YhwavAudioModule';
