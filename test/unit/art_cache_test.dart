import 'dart:io';

import 'package:bmsc/util/art_cache.dart';
import 'package:path_provider/path_provider.dart';
import 'package:test/test.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('bmsc_art_cache_test_');
    artCacheBaseDirProvider = () async => tempDir;
  });

  tearDown(() async {
    artCacheBaseDirProvider = getApplicationCacheDirectory;
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('resolveArtCacheFile completes without self-deadlock on cache hit',
      () async {
    final artDir = Directory('${tempDir.path}/art')..createSync();
    final cached = File('${artDir.path}/cover_deadlock_test.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xD9]);

    final uri =
        Uri.parse('http://i0.hdslb.com/bfs/archive/cover_deadlock_test.jpg');
    final resolved =
        await resolveArtCacheFile(uri).timeout(const Duration(seconds: 2));
    expect(resolved, isNotNull);
    expect(resolved!.toFilePath(), cached.path);

    // Second call (after whenComplete cleaned _inflight) also resolves cleanly.
    final resolved2 =
        await resolveArtCacheFile(uri).timeout(const Duration(seconds: 2));
    expect(resolved2?.toFilePath(), cached.path);
  });

  test('resolveArtCacheFile shares concurrent inflight calls cleanly',
      () async {
    final artDir = Directory('${tempDir.path}/art')..createSync();
    final cached = File('${artDir.path}/cover_concurrent_test.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xD9]);
    final uri =
        Uri.parse('http://i0.hdslb.com/bfs/archive/cover_concurrent_test.jpg');

    final results = await Future.wait([
      resolveArtCacheFile(uri),
      resolveArtCacheFile(uri),
    ]).timeout(const Duration(seconds: 2));
    expect(results[0]?.toFilePath(), cached.path);
    expect(results[1]?.toFilePath(), cached.path);
  });

  test('resolveArtCacheFile passes file:// URIs through unchanged', () async {
    final local = Uri.file('${tempDir.path}/local.jpg');
    final resolved = await resolveArtCacheFile(local);
    expect(resolved, local);
  });
}
