import 'dart:io';

import 'package:bmsc/database_manager.dart';
import 'package:bmsc/service/bilibili_service.dart';
import 'package:bmsc/util/art_cache.dart';
import 'package:bmsc/util/local_file_names.dart';
import 'package:bmsc/util/logger.dart';
import 'package:bmsc/util/mp4_metadata_writer.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;

final _logger = LoggerUtils.getLogger('AudioExport');
const _mediaChannel = MethodChannel('bmsc/overlay');

/// Android 的 Music 等共享媒体目录只允许创建音频文件（#31）。
/// 临时文件与目标同目录以支持原子改名，前缀点避免媒体库扫描半成品。
class AudioExportPaths {
  final String target;
  final bool android;

  AudioExportPaths(this.target, {bool? android})
      : android = android ?? Platform.isAndroid;

  String _temporary(String suffix) => android
      ? path.join(
          path.dirname(target), '.bmsc.${path.basename(target)}.$suffix.m4a')
      : '$target.$suffix';

  String get tagged => _temporary('tagtmp');

  // 旧版 Download 目录中已有的 .temp 可以原地续传。
  String get partial {
    final legacy = '$target.temp';
    return android && !File(legacy).existsSync() ? _temporary('temp') : legacy;
  }

  Iterable<String> get all => {
        target,
        _temporary('temp'),
        tagged,
        '$target.temp',
        '$target.tagtmp',
      };
}

/// 曲目导出所需的展示元信息与封面地址。
class TrackExportInfo {
  final String title;
  final String artist;
  final String? album;
  final String? artUri;

  const TrackExportInfo({
    required this.title,
    required this.artist,
    this.album,
    this.artUri,
  });
}

/// 从本地缓存（缺失时补拉视频详情）解析 `(bvid, cid)` 的导出元信息。
Future<TrackExportInfo> loadTrackExportInfo(String bvid, int cid) async {
  var entities = await DatabaseManager.getEntities(bvid);
  var entity = entities.where((e) => e.cid == cid).firstOrNull;
  if (entity == null) {
    try {
      await (await BilibiliService.instance).getVidDetail(bvid: bvid);
      entities = await DatabaseManager.getEntities(bvid);
      entity = entities.where((e) => e.cid == cid).firstOrNull;
    } catch (e) {
      _logger.warning('loadTrackExportInfo getVidDetail failed ($bvid): $e');
    }
  }
  if (entity != null) {
    final resolved = resolveTrackExportMetadata(
      partTitle: entity.partTitle,
      bvidTitle: entity.bvidTitle,
      artist: entity.artist,
      isMultiPart: entities.length > 1,
    );
    return TrackExportInfo(
      title: resolved.title,
      artist: resolved.artist,
      album: resolved.album,
      artUri: entity.artUri.isEmpty ? null : entity.artUri,
    );
  }
  final meta = await DatabaseManager.getMeta(bvid);
  if (meta != null) {
    return TrackExportInfo(
      title: meta.title.trim(),
      artist: meta.artist.trim(),
      artUri: meta.artUri.isEmpty ? null : meta.artUri,
    );
  }
  return const TrackExportInfo(title: '', artist: '');
}

/// 加载封面字节（复用全局封面缓存，失败/超时返回 null，不阻塞导出）。
Future<Uint8List?> loadExportCoverBytes(String? artUri) async {
  if (artUri == null || artUri.isEmpty) return null;
  final parsed = Uri.tryParse(artUri);
  if (parsed == null) return null;
  var stage = 'resolve';
  try {
    final fileUri =
        await resolveArtCacheFile(parsed).timeout(const Duration(seconds: 5));
    if (fileUri == null) return null;
    stage = 'read($fileUri)';
    final file = File(fileUri.toFilePath());
    if (!await file.exists()) return null;
    final len = await file.length();
    if (len <= 0 || len > 4 * 1024 * 1024) return null;
    return await file.readAsBytes();
  } catch (e) {
    _logger.warning('loadExportCoverBytes failed at $stage ($artUri): $e');
    return null;
  }
}

/// 将 [source] 写入 [target] 并嵌入 MP4 元数据标签（歌名/歌手/专辑/封面）。
///
/// 全程先写临时文件再原子改名，确保 Android MediaStore 首次扫描即读到完整
/// 标签；写标签失败或非 MP4 容器时回退为直接拷贝/移动，不导致下载失败。
/// [moveSource] 为 true 时（下载临时文件收尾场景），成功后删除 [source]。
Future<void> writeAudioWithMetadata({
  required File source,
  required File target,
  required TrackExportInfo info,
  bool moveSource = false,
}) async {
  final coverBytes = await loadExportCoverBytes(info.artUri);
  final metadata = AudioTagMetadata(
    title: info.title,
    artist: info.artist,
    album: info.album,
    coverBytes: coverBytes,
  );

  final tempOut = File(AudioExportPaths(target.path).tagged);
  var tagged = false;
  if (!metadata.isEmpty) {
    try {
      tagged = await writeMp4Metadata(source, tempOut, metadata);
    } catch (e) {
      _logger.warning('writeMp4Metadata failed for ${target.path}: $e');
      tagged = false;
    }
  }

  if (tagged && await tempOut.exists()) {
    if (await target.exists()) {
      await target.delete();
    }
    await tempOut.rename(target.path);
    if (moveSource && await source.exists()) {
      try {
        await source.delete();
      } catch (e) {
        _logger.warning('delete source temp failed: ${source.path}, $e');
      }
    }
  } else {
    if (await tempOut.exists()) {
      try {
        await tempOut.delete();
      } catch (_) {}
    }
    if (await target.exists()) {
      await target.delete();
    }
    if (moveSource) {
      await source.rename(target.path);
    } else {
      await source.copy(target.path);
    }
  }

  await notifyAndroidMediaScanner(target.path);
}

/// 通知 Android MediaStore 立即扫描新写入的音频文件，使系统音乐播放器
/// 能及时识别内嵌歌名/歌手/封面标签。非 Android 或测试环境静默跳过。
Future<void> notifyAndroidMediaScanner(String filePath) async {
  if (!Platform.isAndroid) return;
  try {
    await _mediaChannel.invokeMethod<void>('scanMediaFile', {'path': filePath});
  } catch (_) {}
}
