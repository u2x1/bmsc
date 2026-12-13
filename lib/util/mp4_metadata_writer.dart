/// 纯 Dart 流式 MP4/fMP4（M4A）元数据写入器。
///
/// B 站 DASH 音频流是 ISO-BMFF 分片 MP4（`ftyp` + `moov` + `sidx` + `moof`/`mdat`），
/// 其 `moov/udta/meta/ilst` 默认仅含编码器信息（`©too`、`desc`），没有歌名/歌手/
/// 专辑/封面标签；部分文件甚至不含 `udta`/`meta`/`ilst`。
///
/// 相比 `audio_metadata_reader` 自带的 `Mp4Writer`（只能替换已有 `ilst`，缺失时
/// 静默不写，且整文件读入内存两次易在大文件上 OOM）：
/// 1. `udta`/`meta`/`hdlr`/`ilst` 缺失时自动补建，已有时保留非冲突原标签；
/// 2. `moov` 大小变化时同步修正 `stco`/`co64`、`moof/traf/tfhd`（存在
///    `base-data-offset-present` 标志时）与 `mfra/tfra` 中的绝对文件偏移；
/// 3. `mdat`/`sidx` 等大 box 按 256KB 流式拷贝，百 MB Hi-Res 音频也仅占极少内存。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// 写入音频文件的元数据字段；null 或空串表示不覆盖/不写入对应标签。
class AudioTagMetadata {
  final String? title;
  final String? artist;
  final String? album;
  final Uint8List? coverBytes;

  const AudioTagMetadata({
    this.title,
    this.artist,
    this.album,
    this.coverBytes,
  });

  bool get isEmpty =>
      (title == null || title!.isEmpty) &&
      (artist == null || artist!.isEmpty) &&
      (album == null || album!.isEmpty) &&
      (coverBytes == null || coverBytes!.isEmpty);
}

const _fourCcNam = [0xA9, 0x6E, 0x61, 0x6D]; // ©nam
const _fourCcArt = [0xA9, 0x41, 0x52, 0x54]; // ©ART
const _fourCcAlb = [0xA9, 0x61, 0x6C, 0x62]; // ©alb
const _fourCcCovr = [0x63, 0x6F, 0x76, 0x72]; // covr

const _copyChunkBytes = 256 * 1024;
const _maxInspectBoxBytes = 4 * 1024 * 1024;

/// 将 [metadata] 写入 MP4/M4A 文件 [source]，流式输出到 [destination]。
///
/// 返回 `true` 表示成功写出带标签的文件；若 [source] 不是 MP4 容器（首个 box
/// 非 `ftyp`）或缺少 `moov`，返回 `false` 且不修改 [source]。
Future<bool> writeMp4Metadata(
  File source,
  File destination,
  AudioTagMetadata metadata,
) async {
  if (metadata.isEmpty) return false;

  final reader = await source.open();
  try {
    final fileLength = await reader.length();
    if (fileLength < 16) return false;

    // 先校验首个 box 是否为 ftyp，避免把 FLAC/MP3 等非 MP4 文件头误当超大 box 尺寸抛错
    await reader.setPosition(0);
    final probe = await reader.read(8);
    if (probe.length < 8 ||
        probe[4] != 0x66 || // 'f'
        probe[5] != 0x74 || // 't'
        probe[6] != 0x79 || // 'y'
        probe[7] != 0x70) { // 'p'
      return false;
    }

    final topBoxes = await _scanTopLevelBoxes(reader, fileLength);
    if (topBoxes.isEmpty || topBoxes.first.type != 'ftyp') {
      return false;
    }

    final moovIndex = topBoxes.indexWhere((b) => b.type == 'moov');
    if (moovIndex < 0) return false;

    final moovBox = topBoxes[moovIndex];
    final moovPayloadLen = moovBox.totalSize - moovBox.headerSize;
    if (moovPayloadLen < 0 || moovPayloadLen > 64 * 1024 * 1024) {
      return false;
    }

    await reader.setPosition(moovBox.start + moovBox.headerSize);
    final oldMoovPayload = await reader.read(moovPayloadLen);
    if (oldMoovPayload.length != moovPayloadLen) {
      throw const FormatException('Truncated moov box');
    }

    var newMoovPayload = _rewriteMoovPayload(oldMoovPayload, metadata);
    final newMoovHeaderSize = newMoovPayload.length + 8 <= 0xFFFFFFFF ? 8 : 16;
    final newMoovTotalSize = newMoovHeaderSize + newMoovPayload.length;
    final delta = newMoovTotalSize - moovBox.totalSize;
    final shiftStart = moovBox.start + moovBox.totalSize;

    if (delta != 0) {
      newMoovPayload = _adjustChunkOffsets(newMoovPayload, delta, shiftStart);
    }

    final newMoovBytes = _wrapBox('moov'.codeUnits, newMoovPayload);

    final writer = await destination.open(mode: FileMode.write);
    try {
      for (var i = 0; i < topBoxes.length; i++) {
        final box = topBoxes[i];
        if (i == moovIndex) {
          await writer.writeFrom(newMoovBytes);
          continue;
        }
        if (delta != 0 &&
            box.start >= shiftStart &&
            box.totalSize <= _maxInspectBoxBytes) {
          if (box.type == 'moof') {
            await reader.setPosition(box.start);
            final raw = await reader.read(box.totalSize);
            if (raw.length != box.totalSize) {
              throw const FormatException('Truncated moof box');
            }
            _adjustMoofBaseDataOffsetsInPlace(raw, box.headerSize, delta, shiftStart);
            await writer.writeFrom(raw);
            continue;
          }
          if (box.type == 'mfra') {
            await reader.setPosition(box.start);
            final raw = await reader.read(box.totalSize);
            if (raw.length != box.totalSize) {
              throw const FormatException('Truncated mfra box');
            }
            _adjustMfraOffsetsInPlace(raw, box.headerSize, delta, shiftStart);
            await writer.writeFrom(raw);
            continue;
          }
        }
        await _copyRange(reader, writer, box.start, box.totalSize);
      }
      await writer.flush();
    } finally {
      await writer.close();
    }
    return true;
  } finally {
    await reader.close();
  }
}

/// 通过比对文件尾部字节判断两个音频文件是否包含相同音频载荷。
///
/// 写入 `moov` 标签只会改动文件头部，文件尾部的 `mdat` 音频载荷完全不变；
/// 据此可在重复导出缓存时识别「已导出的同一首（含已写标签与旧版无标签）」，
/// 避免与同名不同分 P 混淆。
Future<bool> hasSameAudioTail(
  File a,
  File b, {
  int sampleBytes = 4096,
}) async {
  if (!await a.exists() || !await b.exists()) return false;
  final lenA = await a.length();
  final lenB = await b.length();
  if (lenA == 0 || lenB == 0) return false;
  final compareLen = min(sampleBytes, min(lenA, lenB));
  if (compareLen < 16 && lenA != lenB) return false;

  final rafA = await a.open();
  final rafB = await b.open();
  try {
    await rafA.setPosition(lenA - compareLen);
    await rafB.setPosition(lenB - compareLen);
    final tailA = await rafA.read(compareLen);
    final tailB = await rafB.read(compareLen);
    if (tailA.length != tailB.length) return false;
    for (var i = 0; i < tailA.length; i++) {
      if (tailA[i] != tailB[i]) return false;
    }
    return true;
  } finally {
    await rafA.close();
    await rafB.close();
  }
}

class _BoxSpan {
  final int start;
  final int headerSize;
  final int totalSize;
  final String type;

  const _BoxSpan({
    required this.start,
    required this.headerSize,
    required this.totalSize,
    required this.type,
  });
}

Future<List<_BoxSpan>> _scanTopLevelBoxes(
  RandomAccessFile reader,
  int fileLength,
) async {
  final boxes = <_BoxSpan>[];
  var offset = 0;
  while (offset < fileLength) {
    if (fileLength - offset < 8) {
      throw const FormatException('Truncated MP4 top-level box header');
    }
    await reader.setPosition(offset);
    final header = await reader.read(8);
    final bd = ByteData.sublistView(header);
    final size32 = bd.getUint32(0, Endian.big);
    final typeBytes = header.sublist(4, 8);
    if (typeBytes.every((b) => b == 0)) {
      throw const FormatException('Invalid zero MP4 box type');
    }
    var headerSize = 8;
    int totalSize;
    if (size32 == 1) {
      if (fileLength - offset < 16) {
        throw const FormatException('Truncated 64-bit MP4 box header');
      }
      final ext = await reader.read(8);
      totalSize = ByteData.sublistView(ext).getUint64(0, Endian.big);
      headerSize = 16;
    } else if (size32 == 0) {
      totalSize = fileLength - offset;
    } else {
      totalSize = size32;
    }
    if (totalSize < headerSize || offset + totalSize > fileLength) {
      throw const FormatException('MP4 box size out of bounds');
    }
    boxes.add(_BoxSpan(
      start: offset,
      headerSize: headerSize,
      totalSize: totalSize,
      type: String.fromCharCodes(typeBytes),
    ));
    offset += totalSize;
  }
  return boxes;
}

class _ChildBox {
  final List<int> typeBytes;
  final String type;
  final Uint8List payload;

  const _ChildBox({
    required this.typeBytes,
    required this.type,
    required this.payload,
  });
}

List<_ChildBox> _parseChildBoxes(Uint8List data) {
  final boxes = <_ChildBox>[];
  var offset = 0;
  final bd = ByteData.sublistView(data);
  while (offset < data.length) {
    if (data.length - offset < 8) {
      throw const FormatException('Truncated nested MP4 box header');
    }
    final size32 = bd.getUint32(offset, Endian.big);
    final typeBytes = data.sublist(offset + 4, offset + 8);
    var headerSize = 8;
    int totalSize;
    if (size32 == 1) {
      if (data.length - offset < 16) {
        throw const FormatException('Truncated 64-bit nested MP4 box header');
      }
      totalSize = bd.getUint64(offset + 8, Endian.big);
      headerSize = 16;
    } else if (size32 == 0) {
      totalSize = data.length - offset;
    } else {
      totalSize = size32;
    }
    if (totalSize < headerSize || offset + totalSize > data.length) {
      throw const FormatException('Nested MP4 box extends beyond parent');
    }
    boxes.add(_ChildBox(
      typeBytes: typeBytes,
      type: String.fromCharCodes(typeBytes),
      payload: Uint8List.sublistView(
          data, offset + headerSize, offset + totalSize),
    ));
    offset += totalSize;
  }
  return boxes;
}

Uint8List _rewriteMoovPayload(
  Uint8List moovPayload,
  AudioTagMetadata metadata,
) {
  final children = _parseChildBoxes(moovPayload);
  final out = BytesBuilder(copy: false);
  var handledUdta = false;

  for (final child in children) {
    if (child.type == 'udta' && !handledUdta) {
      handledUdta = true;
      final newUdtaPayload = _rewriteUdtaPayload(child.payload, metadata);
      out.add(_wrapBox('udta'.codeUnits, newUdtaPayload));
    } else {
      out.add(_wrapBox(child.typeBytes, child.payload));
    }
  }

  if (!handledUdta) {
    out.add(_wrapBox('udta'.codeUnits, _buildMetaBox(metadata)));
  }

  return out.toBytes();
}

Uint8List _rewriteUdtaPayload(
  Uint8List udtaPayload,
  AudioTagMetadata metadata,
) {
  final children = _parseChildBoxes(udtaPayload);
  final out = BytesBuilder(copy: false);
  var handledMeta = false;

  for (final child in children) {
    if (child.type == 'meta' && !handledMeta) {
      handledMeta = true;
      final newMetaPayload = _rewriteMetaPayload(child.payload, metadata);
      out.add(_wrapBox('meta'.codeUnits, newMetaPayload));
    } else {
      out.add(_wrapBox(child.typeBytes, child.payload));
    }
  }

  if (!handledMeta) {
    out.add(_buildMetaBox(metadata));
  }

  return out.toBytes();
}

Uint8List _rewriteMetaPayload(
  Uint8List metaPayload,
  AudioTagMetadata metadata,
) {
  final prefixLen = _metaPrefixLength(metaPayload);
  final prefix = metaPayload.sublist(0, prefixLen);
  final children = _parseChildBoxes(
      Uint8List.sublistView(metaPayload, prefixLen));

  final hasHdlr = children.any((c) => c.type == 'hdlr');
  final out = BytesBuilder(copy: false);
  out.add(prefix);
  if (!hasHdlr) {
    out.add(_buildMdirHdlrBox());
  }

  var handledIlst = false;
  for (final child in children) {
    if (child.type == 'ilst' && !handledIlst) {
      handledIlst = true;
      final newIlstPayload = _rewriteIlstPayload(child.payload, metadata);
      out.add(_wrapBox('ilst'.codeUnits, newIlstPayload));
    } else {
      out.add(_wrapBox(child.typeBytes, child.payload));
    }
  }

  if (!handledIlst) {
    out.add(_wrapBox(
        'ilst'.codeUnits, _rewriteIlstPayload(Uint8List(0), metadata)));
  }

  return out.toBytes();
}

Uint8List _buildMetaBox(AudioTagMetadata metadata) {
  final payload = BytesBuilder(copy: false)
    ..add(const [0, 0, 0, 0]) // FullBox version=0, flags=0
    ..add(_buildMdirHdlrBox())
    ..add(_wrapBox(
        'ilst'.codeUnits, _rewriteIlstPayload(Uint8List(0), metadata)));
  return _wrapBox('meta'.codeUnits, payload.toBytes());
}

/// 标准 iTunes `mdir`/`appl` handler box（33 字节），Android Stagefright 与
/// Apple AVFoundation 解析 `meta/ilst` 均依赖该 handler。
Uint8List _buildMdirHdlrBox() {
  final payload = BytesBuilder(copy: false)
    ..add(const [0, 0, 0, 0]) // version + flags
    ..add(const [0, 0, 0, 0]) // pre_defined
    ..add('mdir'.codeUnits) // handler_type
    ..add('appl'.codeUnits) // manufacturer (reserved[0])
    ..add(const [0, 0, 0, 0, 0, 0, 0, 0]) // reserved[1..2]
    ..add(const [0]); // empty NUL-terminated name
  return _wrapBox('hdlr'.codeUnits, payload.toBytes());
}

int _metaPrefixLength(Uint8List data) {
  if (data.length < 4) {
    throw const FormatException('Malformed meta box');
  }
  if (data.length >= 8 && _looksLikeBoxHeader(data, 0, data.length)) {
    return 0;
  }
  return 4;
}

bool _looksLikeBoxHeader(Uint8List data, int offset, int limit) {
  if (offset + 8 > limit) return false;
  final size = ByteData.sublistView(data, offset, offset + 4)
      .getUint32(0, Endian.big);
  if (size < 8 || size > limit - offset) return false;
  for (var i = 4; i < 8; i++) {
    final b = data[offset + i];
    if (b < 0x20 || b > 0x7E) return false;
  }
  return true;
}

Uint8List _rewriteIlstPayload(
  Uint8List existingPayload,
  AudioTagMetadata metadata,
) {
  final coverFlag = _detectCoverDataTypeFlag(metadata.coverBytes);
  final replaceTypes = <String>{
    if (metadata.title != null && metadata.title!.isNotEmpty)
      String.fromCharCodes(_fourCcNam),
    if (metadata.artist != null && metadata.artist!.isNotEmpty)
      String.fromCharCodes(_fourCcArt),
    if (metadata.album != null && metadata.album!.isNotEmpty)
      String.fromCharCodes(_fourCcAlb),
    if (coverFlag != null) String.fromCharCodes(_fourCcCovr),
  };

  final out = BytesBuilder(copy: false);
  if (existingPayload.isNotEmpty) {
    for (final child in _parseChildBoxes(existingPayload)) {
      if (!replaceTypes.contains(child.type)) {
        out.add(_wrapBox(child.typeBytes, child.payload));
      }
    }
  }

  if (metadata.title != null && metadata.title!.isNotEmpty) {
    out.add(_buildTextAtom(_fourCcNam, metadata.title!));
  }
  if (metadata.artist != null && metadata.artist!.isNotEmpty) {
    out.add(_buildTextAtom(_fourCcArt, metadata.artist!));
  }
  if (metadata.album != null && metadata.album!.isNotEmpty) {
    out.add(_buildTextAtom(_fourCcAlb, metadata.album!));
  }
  if (coverFlag != null) {
    out.add(_buildDataAtom(_fourCcCovr, coverFlag, metadata.coverBytes!));
  }

  return out.toBytes();
}

/// 识别封面图格式：JPEG -> 13，PNG -> 14，其余不支持。
int? _detectCoverDataTypeFlag(Uint8List? bytes) {
  if (bytes == null || bytes.length < 8) return null;
  if (bytes[0] == 0xFF && bytes[1] == 0xD8) return 13; // JPEG
  if (bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47) {
    return 14; // PNG
  }
  return null;
}

Uint8List _buildTextAtom(List<int> fourCc, String value) =>
    _buildDataAtom(fourCc, 1, Uint8List.fromList(utf8.encode(value)));

Uint8List _buildDataAtom(List<int> fourCc, int dataTypeFlag, Uint8List value) {
  final dataPayload = BytesBuilder(copy: false)
    ..add(_uint32BE(dataTypeFlag))
    ..add(const [0, 0, 0, 0]) // locale = 0
    ..add(value);
  final dataBox = _wrapBox('data'.codeUnits, dataPayload.toBytes());
  return _wrapBox(fourCc, dataBox);
}

Uint8List _wrapBox(List<int> fourCc, Uint8List payload) {
  final total32 = payload.length + 8;
  final out = BytesBuilder(copy: false);
  if (total32 <= 0xFFFFFFFF) {
    out
      ..add(_uint32BE(total32))
      ..add(fourCc)
      ..add(payload);
  } else {
    out
      ..add(_uint32BE(1))
      ..add(fourCc)
      ..add(_uint64BE(payload.length + 16))
      ..add(payload);
  }
  return out.toBytes();
}

Uint8List _uint32BE(int value) {
  final bytes = Uint8List(4);
  ByteData.sublistView(bytes).setUint32(0, value, Endian.big);
  return bytes;
}

Uint8List _uint64BE(int value) {
  final bytes = Uint8List(8);
  ByteData.sublistView(bytes).setUint64(0, value, Endian.big);
  return bytes;
}

const _chunkOffsetContainers = <String>{
  'trak',
  'mdia',
  'minf',
  'stbl',
  'edts',
  'dinf',
  'mvex',
};

Uint8List _adjustChunkOffsets(Uint8List data, int delta, int shiftStart) {
  final children = _parseChildBoxes(data);
  final out = BytesBuilder(copy: false);
  for (final child in children) {
    if (child.type == 'stco') {
      out.add(_wrapBox(
          child.typeBytes, _adjustStco(child.payload, delta, shiftStart)));
    } else if (child.type == 'co64') {
      out.add(_wrapBox(
          child.typeBytes, _adjustCo64(child.payload, delta, shiftStart)));
    } else if (_chunkOffsetContainers.contains(child.type)) {
      out.add(_wrapBox(
          child.typeBytes, _adjustChunkOffsets(child.payload, delta, shiftStart)));
    } else {
      out.add(_wrapBox(child.typeBytes, child.payload));
    }
  }
  return out.toBytes();
}

Uint8List _adjustStco(Uint8List payload, int delta, int shiftStart) {
  if (payload.length < 8) {
    throw const FormatException('Malformed stco box');
  }
  final copy = Uint8List.fromList(payload);
  final bd = ByteData.sublistView(copy);
  final count = bd.getUint32(4, Endian.big);
  if (8 + count * 4 != copy.length) {
    throw const FormatException('Malformed stco entry count');
  }
  for (var i = 0; i < count; i++) {
    final pos = 8 + i * 4;
    final orig = bd.getUint32(pos, Endian.big);
    if (orig >= shiftStart) {
      final updated = orig + delta;
      if (updated < 0 || updated > 0xFFFFFFFF) {
        throw const FormatException('stco offset overflow');
      }
      bd.setUint32(pos, updated, Endian.big);
    }
  }
  return copy;
}

Uint8List _adjustCo64(Uint8List payload, int delta, int shiftStart) {
  if (payload.length < 8) {
    throw const FormatException('Malformed co64 box');
  }
  final copy = Uint8List.fromList(payload);
  final bd = ByteData.sublistView(copy);
  final count = bd.getUint32(4, Endian.big);
  if (8 + count * 8 != copy.length) {
    throw const FormatException('Malformed co64 entry count');
  }
  for (var i = 0; i < count; i++) {
    final pos = 8 + i * 8;
    final orig = bd.getUint64(pos, Endian.big);
    if (orig >= shiftStart) {
      final updated = orig + delta;
      if (updated < 0) {
        throw const FormatException('co64 offset became negative');
      }
      bd.setUint64(pos, updated, Endian.big);
    }
  }
  return copy;
}

/// 若分片 MP4 的 `moof/traf/tfhd` 显式携带 `base-data-offset-present`
/// （flags & 0x000001），同步平移其中的 64 位绝对偏移。
void _adjustMoofBaseDataOffsetsInPlace(
  Uint8List moofBytes,
  int headerSize,
  int delta,
  int shiftStart,
) {
  final bd = ByteData.sublistView(moofBytes);
  var offset = headerSize;
  while (offset + 8 <= moofBytes.length) {
    final size = bd.getUint32(offset, Endian.big);
    if (size < 8 || offset + size > moofBytes.length) break;
    final type = String.fromCharCodes(moofBytes.sublist(offset + 4, offset + 8));
    if (type == 'traf') {
      var trafOff = offset + 8;
      final trafEnd = offset + size;
      while (trafOff + 8 <= trafEnd) {
        final cSize = bd.getUint32(trafOff, Endian.big);
        if (cSize < 8 || trafOff + cSize > trafEnd) break;
        final cType = String.fromCharCodes(
            moofBytes.sublist(trafOff + 4, trafOff + 8));
        if (cType == 'tfhd' && cSize >= 24) {
          final flags = bd.getUint32(trafOff + 8, Endian.big) & 0xFFFFFF;
          if ((flags & 0x000001) != 0) {
            final baseOffsetPos = trafOff + 16; // hdr(8) + vf(4) + track_id(4)
            final orig = bd.getUint64(baseOffsetPos, Endian.big);
            if (orig >= shiftStart) {
              bd.setUint64(baseOffsetPos, orig + delta, Endian.big);
            }
          }
        }
        trafOff += cSize;
      }
    }
    offset += size;
  }
}

/// 若文件尾部存在 `mfra/tfra` 随机访问索引，平移其中的 `moof_offset`。
void _adjustMfraOffsetsInPlace(
  Uint8List mfraBytes,
  int headerSize,
  int delta,
  int shiftStart,
) {
  final bd = ByteData.sublistView(mfraBytes);
  var offset = headerSize;
  while (offset + 8 <= mfraBytes.length) {
    final size = bd.getUint32(offset, Endian.big);
    if (size < 8 || offset + size > mfraBytes.length) break;
    final type = String.fromCharCodes(mfraBytes.sublist(offset + 4, offset + 8));
    if (type == 'tfra' && size >= 24) {
      final version = mfraBytes[offset + 8];
      final lengthByte = mfraBytes[offset + 19];
      final trafNumLen = ((lengthByte >> 4) & 0x3) + 1;
      final trunNumLen = ((lengthByte >> 2) & 0x3) + 1;
      final sampleNumLen = (lengthByte & 0x3) + 1;
      final entryCount = bd.getUint32(offset + 20, Endian.big);
      final timeLen = version == 1 ? 8 : 4;
      final moofOffLen = version == 1 ? 8 : 4;
      final entrySize =
          timeLen + moofOffLen + trafNumLen + trunNumLen + sampleNumLen;
      var pos = offset + 24;
      final boxEnd = offset + size;
      for (var i = 0; i < entryCount && pos + entrySize <= boxEnd; i++) {
        final moofPos = pos + timeLen;
        if (version == 1) {
          final orig = bd.getUint64(moofPos, Endian.big);
          if (orig >= shiftStart) {
            bd.setUint64(moofPos, orig + delta, Endian.big);
          }
        } else {
          final orig = bd.getUint32(moofPos, Endian.big);
          if (orig >= shiftStart) {
            final updated = orig + delta;
            if (updated >= 0 && updated <= 0xFFFFFFFF) {
              bd.setUint32(moofPos, updated, Endian.big);
            }
          }
        }
        pos += entrySize;
      }
    }
    offset += size;
  }
}

Future<void> _copyRange(
  RandomAccessFile reader,
  RandomAccessFile writer,
  int start,
  int length,
) async {
  await reader.setPosition(start);
  var remaining = length;
  while (remaining > 0) {
    final toRead = min(remaining, _copyChunkBytes);
    final chunk = await reader.read(toRead);
    if (chunk.isEmpty) {
      throw const FormatException('Unexpected EOF while copying MP4 box');
    }
    await writer.writeFrom(chunk);
    remaining -= chunk.length;
  }
}
