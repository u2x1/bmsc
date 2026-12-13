/// 本地音乐导入与下载导出的纯函数工具（不依赖 Flutter，便于单元测试）。
library;

import 'dart:convert';

/// 清理文件名中的路径分隔符与各平台非法字符。
String sanitizeFileName(String name) {
  final cleaned =
      name.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_').trim();
  return cleaned.isEmpty ? '_' : cleaned;
}

/// 按 UTF-8 字节上限安全截断字符串（不切破多字节字符或代理对）。
String clampUtf8(String input, int maxBytes) {
  if (maxBytes <= 0 || input.isEmpty) return '';
  if (utf8.encode(input).length <= maxBytes) return input;
  final buf = StringBuffer();
  var used = 0;
  for (final rune in input.runes) {
    final ch = String.fromCharCode(rune);
    final len = utf8.encode(ch).length;
    if (used + len > maxBytes) break;
    buf.write(ch);
    used += len;
  }
  return buf.toString();
}

/// 解析导出/下载曲目的展示标题、歌手与专辑。
///
/// 单 P 视频优先用视频标题（`bvidTitle`），避免 UP 主上传原始文件名（如 `1`、
/// `export.mp4`）落入 `partTitle` 覆盖真实歌名；多 P 视频用分 P 标题作歌名、
/// 视频标题作专辑名，与播放队列保持一致。
({String title, String artist, String? album}) resolveTrackExportMetadata({
  required String partTitle,
  required String bvidTitle,
  required String artist,
  required bool isMultiPart,
}) {
  final part = partTitle.trim();
  final video = bvidTitle.trim();
  final cleanArtist = artist.trim();
  final title = isMultiPart
      ? (part.isNotEmpty ? part : video)
      : (video.isNotEmpty ? video : part);
  final album = isMultiPart && video.isNotEmpty ? video : null;
  return (title: title, artist: cleanArtist, album: album);
}

/// 生成下载/导出到本地文件夹的可读文件名（如 `歌名 - 歌手.m4a`）。
///
/// 清理非法字符并按 UTF-8 字节上限截断主干，确保追加 ` (cid).m4a.temp` 后仍
/// 低于 Android/Linux ext4/FUSE 的 255 字节文件名限制。元信息均为空时回退
/// 为 `bvid-cid.m4a`。
String buildDownloadFileName({
  required String title,
  required String artist,
  required String bvid,
  required int cid,
  String ext = '.m4a',
  int maxStemBytes = 180,
}) {
  final cleanTitle = title.trim();
  final cleanArtist = artist.trim();
  String rawStem;
  if (cleanTitle.isNotEmpty && cleanArtist.isNotEmpty) {
    rawStem = '$cleanTitle - $cleanArtist';
  } else if (cleanTitle.isNotEmpty) {
    rawStem = cleanTitle;
  } else {
    rawStem = '$bvid-$cid';
  }
  var stem = sanitizeFileName(rawStem)
      .replaceAll(RegExp(r'^[.\s]+|[.\s]+$'), '');
  if (stem.isEmpty || stem == '_') {
    stem = '$bvid-$cid';
  }
  if (utf8.encode(stem).length > maxStemBytes) {
    // 过长时优先保留歌手后缀，截断较长的歌名部分
    if (cleanTitle.isNotEmpty && cleanArtist.isNotEmpty) {
      final safeArtist = clampUtf8(
        sanitizeFileName(cleanArtist).replaceAll(RegExp(r'^[.\s]+|[.\s]+$'), ''),
        60,
      );
      final suffix = safeArtist.isEmpty ? '' : ' - $safeArtist';
      final titleBudget = maxStemBytes - utf8.encode(suffix).length;
      final safeTitle = clampUtf8(
        sanitizeFileName(cleanTitle).replaceAll(RegExp(r'^[.\s]+|[.\s]+$'), ''),
        titleBudget,
      ).trimRight();
      stem = '$safeTitle$suffix'.trim();
    } else {
      stem = clampUtf8(stem, maxStemBytes).trimRight();
    }
    stem = stem.replaceAll(RegExp(r'^[.\s]+|[.\s]+$'), '');
    if (stem.isEmpty) stem = '$bvid-$cid';
  }
  return '$stem$ext';
}

/// 在目标文件名冲突时追加 ` ($cid)` 区分（如同名多 P）。
String appendCidToFileName(String fileName, int cid) {
  final dot = fileName.lastIndexOf('.');
  if (dot > 0) {
    return '${fileName.substring(0, dot)} ($cid)${fileName.substring(dot)}';
  }
  return '$fileName ($cid)';
}

/// 在目标目录中生成不冲突的文件名：
/// `a.mp3` → 冲突时 `a_1.mp3` → `a_2.mp3` ……
/// [exists] 判断候选文件名（不含目录）是否已被占用。
String uniqueFileName(String fileName, bool Function(String candidate) exists) {
  if (!exists(fileName)) return fileName;
  final dot = fileName.lastIndexOf('.');
  final stem = dot > 0 ? fileName.substring(0, dot) : fileName;
  final ext = dot > 0 ? fileName.substring(dot) : '';
  for (var i = 1; i < 1000; i++) {
    final candidate = '${stem}_$i$ext';
    if (!exists(candidate)) return candidate;
  }
  // 极端兜底：时间戳保证唯一
  return '${stem}_${DateTime.now().millisecondsSinceEpoch}$ext';
}

/// 去掉扩展名的文件名（元数据标题缺失时的回退标题）。
String titleFromFileName(String fileName) {
  final dot = fileName.lastIndexOf('.');
  final stem = dot > 0 ? fileName.substring(0, dot) : fileName;
  return stem.isEmpty ? fileName : stem;
}

/// 按图片 MIME 推断封面文件扩展名。
String coverExtensionForMime(String mime) {
  switch (mime.toLowerCase()) {
    case 'image/jpeg':
    case 'image/jpg':
      return '.jpg';
    case 'image/png':
      return '.png';
    case 'image/gif':
      return '.gif';
    case 'image/webp':
      return '.webp';
    default:
      return '.img';
  }
}
