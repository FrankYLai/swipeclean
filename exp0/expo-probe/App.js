// Experiment 0b: STRICTLY READ-ONLY probe. No write/delete APIs are imported or called.
import React, { useCallback, useEffect, useState } from 'react';
import { Button, Image, ScrollView, StyleSheet, Text, View, useWindowDimensions } from 'react-native';
import * as MediaLibrary from 'expo-media-library/legacy';

export default function App() {
  const { width } = useWindowDimensions();
  const [perm, setPerm] = useState(null);
  const [counts, setCounts] = useState(null);
  const [asset, setAsset] = useState(null);
  const [info, setInfo] = useState(null);
  const [error, setError] = useState(null);
  const [imgError, setImgError] = useState(null);

  const load = useCallback(async () => {
    setError(null);
    setImgError(null);
    setCounts(null);
    setAsset(null);
    setInfo(null);
    try {
      const p = await MediaLibrary.requestPermissionsAsync(false);
      setPerm(p);
      if (!p.granted && p.accessPrivileges !== 'limited') return;
      const photos = await MediaLibrary.getAssetsAsync({ mediaType: 'photo', first: 1 });
      const videos = await MediaLibrary.getAssetsAsync({ mediaType: 'video', first: 1 });
      const both = await MediaLibrary.getAssetsAsync({ mediaType: ['photo', 'video'], first: 1 });
      setCounts({ photos: photos.totalCount, videos: videos.totalCount, both: both.totalCount });
      const newest = await MediaLibrary.getAssetsAsync({
        mediaType: 'photo',
        first: 1,
        sortBy: [[MediaLibrary.SortBy.creationTime, false]],
      });
      const a = newest.assets[0];
      setAsset(a || null);
      if (a) setInfo(await MediaLibrary.getAssetInfoAsync(a));
    } catch (e) {
      setError(String(e && e.message ? e.message : e));
    }
  }, []);

  useEffect(() => { load(); }, [load]);

  const aspect = asset && asset.width && asset.height ? asset.width / asset.height : 1;
  const uri = info && info.localUri ? info.localUri : asset ? asset.uri : null;

  return (
    <ScrollView contentContainerStyle={styles.c}>
      <Text style={styles.h}>Photo library probe (read-only)</Text>
      <Text style={styles.big}>Permission: {perm ? perm.status : '...'}</Text>
      <Text style={styles.big}>accessPrivileges: {perm ? String(perm.accessPrivileges) : '...'}</Text>
      {counts && (
        <View style={styles.box}>
          <Text style={styles.t}>Photos: {counts.photos}</Text>
          <Text style={styles.t}>Videos: {counts.videos}</Text>
          <Text style={styles.t}>Photos + videos: {counts.both}</Text>
        </View>
      )}
      {asset && (
        <View>
          <Text style={styles.small}>newest: {asset.filename} ({asset.width}x{asset.height})</Text>
          <Text style={styles.small}>asset uri: {asset.uri}</Text>
          <Text style={styles.small}>localUri: {info && info.localUri ? info.localUri : '(none)'}</Text>
          {uri && (
            <Image
              source={{ uri }}
              style={{ width, height: width / aspect, backgroundColor: '#ddd' }}
              resizeMode="contain"
              onError={(e) => setImgError(e.nativeEvent && e.nativeEvent.error)}
            />
          )}
        </View>
      )}
      {imgError ? <Text style={styles.err}>Image error: {String(imgError)}</Text> : null}
      {error ? <Text style={styles.err}>Error: {error}</Text> : null}
      <View style={styles.btn}><Button title="Reload" onPress={load} /></View>
    </ScrollView>
  );
}

const styles = StyleSheet.create({
  c: { paddingTop: 60, paddingBottom: 40 },
  h: { fontSize: 18, fontWeight: '600', paddingHorizontal: 12, marginBottom: 8 },
  big: { fontSize: 22, fontWeight: '700', paddingHorizontal: 12 },
  box: { padding: 12 },
  t: { fontSize: 18 },
  small: { fontSize: 12, paddingHorizontal: 12, color: '#444' },
  err: { color: 'red', fontSize: 16, padding: 12 },
  btn: { margin: 12 },
});
