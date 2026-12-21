import 'dart:io';

import 'package:bmsc/util/audio_export.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late String target;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('bmsc-export-');
    target = path.join(dir.path, '分集 - 歌手.m4a');
  });
  tearDown(() => dir.delete(recursive: true));

  test('Android Music 目录中的下载和标签临时文件都保留音频扩展名（#31）', () {
    final files = AudioExportPaths(target, android: true);
    expect(files.partial, isNot(files.tagged));
    for (final file in [files.partial, files.tagged]) {
      expect(path.dirname(file), dir.path);
      expect(path.basename(file), startsWith('.'));
      expect(path.extension(file), '.m4a');
    }
    expect(files.all, containsAll([target, files.partial, files.tagged]));
  });

  test('升级后复用旧临时文件，取消任务时同时清理新旧文件名', () async {
    final files = AudioExportPaths(target, android: true);
    final newPartial = files.partial;
    await File('$target.temp').writeAsString('unfinished');
    expect(files.partial, '$target.temp');
    expect(
        files.all, containsAll([newPartial, '$target.temp', '$target.tagtmp']));
  });

  test('其他平台沿用原来的文件名', () {
    final files = AudioExportPaths(target, android: false);
    expect(files.partial, '$target.temp');
    expect(files.tagged, '$target.tagtmp');
  });
}
