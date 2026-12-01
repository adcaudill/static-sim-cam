// static-sim-cam compatibility app for expo-camera.
//
// Opens the back camera with barcode scanning on, takes one photo once the
// camera is ready, and writes what it observed to Documents/status.json, which
// Compat/run.sh asserts on. Nothing here knows about static-sim-cam.
import { CameraView, useCameraPermissions } from 'expo-camera';
import { File, Paths } from 'expo-file-system';
import { useEffect, useRef, useState } from 'react';
import { StyleSheet, Text, View } from 'react-native';

type Status = {
  library: string;
  permission: string;
  ready: boolean;
  code: string;
  photo: string;
  error: string;
};

export default function App() {
  const [permission, requestPermission] = useCameraPermissions();
  const camera = useRef<CameraView>(null);
  const photoTaken = useRef(false);
  const [status, setStatus] = useState<Status>({
    library: 'expo-camera',
    permission: 'unknown',
    ready: false,
    code: '-',
    photo: '-',
    error: '',
  });
  const update = (patch: Partial<Status>) => setStatus((s) => ({ ...s, ...patch }));

  useEffect(() => {
    if (!permission) return;
    update({ permission: permission.status });
    if (!permission.granted && permission.canAskAgain) requestPermission();
  }, [permission]);

  useEffect(() => {
    new File(Paths.document, 'status.json').write(JSON.stringify(status)).catch(() => {});
  }, [status]);

  const onReady = async () => {
    update({ ready: true });
    if (photoTaken.current) return;
    photoTaken.current = true;
    try {
      const picture = await camera.current?.takePictureAsync({ quality: 0.9 });
      update({ photo: picture ? `${picture.width}x${picture.height}` : 'none' });
    } catch (e) {
      update({ error: `takePictureAsync: ${String(e)}` });
    }
  };

  return (
    <View style={styles.container}>
      {permission?.granted ? (
        <CameraView
          ref={camera}
          style={StyleSheet.absoluteFill}
          facing="back"
          barcodeScannerSettings={{ barcodeTypes: ['qr', 'code128'] }}
          onCameraReady={onReady}
          onMountError={(e) => update({ error: `mount: ${e.message}` })}
          onBarcodeScanned={(r) => update({ code: `${r.type}:${r.data}` })}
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
