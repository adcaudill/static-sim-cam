// static-sim-cam compatibility app for react-native-vision-camera (v5).
//
// Opens the back camera with a preview, a code-scanning object output and a
// photo output, takes one photo once the session has started, and writes what
// it observed to Documents/status.json, which Compat/run.sh asserts on.
// Nothing here knows about static-sim-cam.
import { File, Paths } from 'expo-file-system';
import { useEffect, useRef, useState } from 'react';
import { StyleSheet, Text, View } from 'react-native';
import {
  Camera,
  isScannedCode,
  useCameraDevice,
  useCameraPermission,
  useObjectOutput,
  usePhotoOutput,
} from 'react-native-vision-camera';

type Status = {
  library: string;
  permission: string;
  device: string;
  ready: boolean;
  code: string;
  photo: string;
  photoRaw: string;
  error: string;
};

export default function App() {
  const { hasPermission, requestPermission } = useCameraPermission();
  const device = useCameraDevice('back');
  const photoTaken = useRef(false);
  const [status, setStatus] = useState<Status>({
    library: 'react-native-vision-camera',
    permission: 'unknown',
    device: '-',
    ready: false,
    code: '-',
    photo: '-',
    photoRaw: '-',
    error: '',
  });
  const update = (patch: Partial<Status>) => setStatus((s) => ({ ...s, ...patch }));

  const photoOutput = usePhotoOutput();
  const objectOutput = useObjectOutput({
    types: ['qr', 'code-128'],
    onObjectsScanned: (objects) => {
      const code = objects.find(isScannedCode);
      if (code) update({ code: `${code.type}:${code.value ?? ''}` });
    },
  });

  useEffect(() => {
    update({ permission: hasPermission ? 'granted' : 'denied' });
    if (!hasPermission) requestPermission();
  }, [hasPermission]);

  useEffect(() => {
    update({ device: device?.localizedName ?? 'none' });
  }, [device]);

  useEffect(() => {
    new File(Paths.document, 'status.json').write(JSON.stringify(status)).catch(() => {});
  }, [status]);

  const onStarted = async () => {
    update({ ready: true });
    if (photoTaken.current) return;
    photoTaken.current = true;
    try {
      const photo = await photoOutput.capturePhoto({}, {});
      // width/height are the stored pixels; `orientation` is applied lazily via
      // EXIF (as on hardware), so report the size as displayed.
      const quarterTurn = photo.orientation === 'left' || photo.orientation === 'right';
      const [w, h] = quarterTurn ? [photo.height, photo.width] : [photo.width, photo.height];
      update({ photo: `${w}x${h}`, photoRaw: `${photo.width}x${photo.height} ${photo.orientation}` });
    } catch (e) {
      update({ error: `capturePhoto: ${String(e)}` });
    }
  };

  return (
    <View style={styles.container}>
      {hasPermission && device ? (
        <Camera
          style={StyleSheet.absoluteFill}
          isActive={true}
          device={device}
          // The default, 'device', needs an accelerometer, which the simulator
          // lacks: VisionCamera throws and the app crashes.
          orientationSource="interface"
          outputs={[photoOutput, objectOutput]}
          onStarted={onStarted}
          onError={(e) => update({ error: `session: ${e.message}` })}
        />
      ) : null}
      <Text style={styles.status} testID="status">
        {JSON.stringify(status, null, 1)}
      </Text>
    </View>
  );
}

const styles = StyleSheet.create({
  container: { flex: 1, backgroundColor: '#000' },
  status: {
    position: 'absolute',
    bottom: 40,
    left: 12,
    right: 12,
    color: '#fff',
    backgroundColor: 'rgba(0,0,0,0.6)',
    fontFamily: 'Menlo',
    fontSize: 11,
    padding: 6,
  },
});
