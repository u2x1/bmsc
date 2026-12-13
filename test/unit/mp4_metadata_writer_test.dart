import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:bmsc/util/mp4_metadata_writer.dart';
import 'package:test/test.dart';

Uint8List _u32(int v) {
  final b = Uint8List(4);
  ByteData.sublistView(b).setUint32(0, v, Endian.big);
  return b;
}

Uint8List _u64(int v) {
  final b = Uint8List(8);
  ByteData.sublistView(b).setUint64(0, v, Endian.big);
  return b;
}

Uint8List _box(List<int> fourCc, List<int> payload) {
  final out = BytesBuilder(copy: false)
    ..add(_u32(8 + payload.length))
    ..add(fourCc)
    ..add(payload);
  return out.toBytes();
}

Uint8List _boxStr(String type, List<int> payload) =>
    _box(type.codeUnits, payload);

Uint8List _ftypBox() {
  final payload = BytesBuilder(copy: false)
    ..add('iso5'.codeUnits)
    ..add(_u32(512))
    ..add('iso5'.codeUnits)
    ..add('iso6'.codeUnits)
    ..add('mp41'.codeUnits);
  return _boxStr('ftyp', payload.toBytes());
}

Uint8List _mvhdBox({int timescale = 1000, int duration = 123000}) {
  final payload = Uint8List(100);
  final bd = ByteData.sublistView(payload);
  bd.setUint32(12, timescale, Endian.big);
  bd.setUint32(16, duration, Endian.big);
  return _boxStr('mvhd', payload);
}

Uint8List _stcoBox(List<int> offsets) {
  final payload = BytesBuilder(copy: false)
    ..add(const [0, 0, 0, 0])
    ..add(_u32(offsets.length));
  for (final off in offsets) {
    payload.add(_u32(off));
  }
  return _boxStr('stco', payload.toBytes());
}

Uint8List _co64Box(List<int> offsets) {
  final payload = BytesBuilder(copy: false)
    ..add(const [0, 0, 0, 0])
    ..add(_u32(offsets.length));
  for (final off in offsets) {
    payload.add(_u64(off));
  }
  return _boxStr('co64', payload.toBytes());
}

Uint8List _trakBox(Uint8List offsetBox) {
  final stbl = _boxStr('stbl', offsetBox);
  final minf = _boxStr('minf', stbl);
  final mdia = _boxStr('mdia', minf);
  return _boxStr('trak', mdia);
}

Uint8List _bilibiliUdtaBox() {
  Uint8List textAtom(List<int> fourCc, String val) {
    final dataPayload = BytesBuilder(copy: false)
      ..add(_u32(1))
      ..add(_u32(0))
      ..add(utf8.encode(val));
    return _box(fourCc, _boxStr('data', dataPayload.toBytes()));
  }

  final hdlrPayload = BytesBuilder(copy: false)
    ..add(const [0, 0, 0, 0, 0, 0, 0, 0])
    ..add('mdir'.codeUnits)
    ..add('appl'.codeUnits)
    ..add(const [0, 0, 0, 0, 0, 0, 0, 0, 0]);
  final ilst = _boxStr(
      'ilst',
      (BytesBuilder(copy: false)
            ..add(textAtom([0xA9, 0x74, 0x6F, 0x6F], 'Lavf61.7.105'))
            ..add(textAtom(
                'desc'.codeUnits, 'Packed by Bilibili XCoder v2.0.2')))
          .toBytes());
  final meta = _boxStr(
      'meta',
      (BytesBuilder(copy: false)
            ..add(const [0, 0, 0, 0])
            ..add(_boxStr('hdlr', hdlrPayload.toBytes()))
            ..add(ilst))
          .toBytes());
  return _boxStr('udta', meta);
}

Uint8List _moofBox({int? baseDataOffset}) {
  final flags = baseDataOffset != null ? 0x000001 : 0x020038;
  final tfhdPayload = BytesBuilder(copy: false)
    ..add(_u32(flags))
    ..add(_u32(1)); // track_id
  if (baseDataOffset != null) {
    tfhdPayload.add(_u64(baseDataOffset));
  } else {
    tfhdPayload.add(Uint8List(12));
  }
  final traf = _boxStr('traf', _boxStr('tfhd', tfhdPayload.toBytes()));
  final mfhd = _boxStr('mfhd', Uint8List(8));
  return _boxStr('moof', (BytesBuilder(copy: false)..add(mfhd)..add(traf)).toBytes());
}

Uint8List _mfraBox(int moofOffset) {
  final tfraPayload = BytesBuilder(copy: false)
    ..add([1, 0, 0, 0]) // version=1, flags=0
    ..add(_u32(1)) // track_id
    ..add([0, 0, 0, 0]) // length_size_of_* = 1 byte each
    ..add(_u32(1)) // number_of_entry = 1
    ..add(_u64(0)) // time
    ..add(_u64(moofOffset)) // moof_offset
    ..add([1, 1, 1]); // traf/trun/sample numbers
  return _boxStr('mfra', _boxStr('tfra', tfraPayload.toBytes()));
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('bmsc-mp4-tag-');
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('B 站分片 MP4（已有 udta/meta/ilst）：写入歌名/歌手/专辑/封面并保留原原子', () async {
    final ftyp = _ftypBox();
    final moov = _boxStr(
      'moov',
      (BytesBuilder(copy: false)
            ..add(_mvhdBox())
            ..add(_trakBox(_stcoBox(const [])))
            ..add(_bilibiliUdtaBox()))
          .toBytes(),
    );
    final sidx = _boxStr('sidx', Uint8List.fromList(List.generate(32, (i) => i)));
    final moof = _moofBox();
    final mdatPayload = Uint8List.fromList(List.generate(8192, (i) => (i * 13) & 0xFF));
    final mdat = _boxStr('mdat', mdatPayload);

    final src = File('${tempDir.path}/src.m4a');
    final dst = File('${tempDir.path}/dst.m4a');
    await src.writeAsBytes((BytesBuilder(copy: false)
          ..add(ftyp)
          ..add(moov)
          ..add(sidx)
          ..add(moof)
          ..add(mdat))
        .toBytes());

    final fakeJpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4, 0xFF, 0xD9]);
    final ok = await writeMp4Metadata(
      src,
      dst,
      AudioTagMetadata(
        title: '晴天',
        artist: '周杰伦',
        album: '叶惠美',
        coverBytes: fakeJpeg,
      ),
    );
    expect(ok, isTrue);

    final readBack = readMetadata(dst, getImage: true);
    expect(readBack.title, '晴天');
    expect(readBack.artist, '周杰伦');
    expect(readBack.album, '叶惠美');
    expect(readBack.pictures.length, 1);
    expect(readBack.pictures.first.bytes, fakeJpeg);

    // 保留 B 站原 encoder 描述原子
    final dstBytes = await dst.readAsBytes();
    final ascii = latin1.decode(dstBytes);
    expect(ascii, contains('Lavf61.7.105'));
    expect(ascii, contains('Packed by Bilibili XCoder v2.0.2'));

    // 音频尾部载荷未改变
    expect(await hasSameAudioTail(src, dst), isTrue);

    // 重复写入应更新而不重复堆叠原子
    final dst2 = File('${tempDir.path}/dst2.m4a');
    final ok2 = await writeMp4Metadata(
      dst,
      dst2,
      const AudioTagMetadata(title: '七里香', artist: '周杰伦'),
    );
    expect(ok2, isTrue);
    final readBack2 = readMetadata(dst2, getImage: true);
    expect(readBack2.title, '七里香');
    expect(readBack2.artist, '周杰伦');
    expect(readBack2.album, '叶惠美'); // 未传 album 时保留旧值
    expect(readBack2.pictures.first.bytes, fakeJpeg);
  });

  test('无 udta/meta/ilst 的 MP4：自动创建并写入 PNG 封面', () async {
    final ftyp = _ftypBox();
    final moov = _boxStr(
      'moov',
      (BytesBuilder(copy: false)
            ..add(_mvhdBox())
            ..add(_trakBox(_stcoBox(const []))))
          .toBytes(),
    );
    final mdat = _boxStr('mdat', Uint8List.fromList(List.filled(1024, 0x42)));

    final src = File('${tempDir.path}/no_udta.m4a');
    final dst = File('${tempDir.path}/tagged.m4a');
    await src.writeAsBytes((BytesBuilder(copy: false)..add(ftyp)..add(moov)..add(mdat)).toBytes());

    final fakePng = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 9, 8, 7]);
    final ok = await writeMp4Metadata(
      src,
      dst,
      AudioTagMetadata(title: '夜曲', artist: 'Jay', coverBytes: fakePng),
    );
    expect(ok, isTrue);

    final meta = readMetadata(dst, getImage: true);
    expect(meta.title, '夜曲');
    expect(meta.artist, 'Jay');
    expect(meta.pictures.single.bytes, fakePng);
  });

  test('普通 MP4（stco 与 co64）：moov 增长后所有 chunk 偏移仍精确指向原媒体字节', () async {
    final ftyp = _ftypBox();
    // 先占位算好 mdat 起点，再回填精确的 stco/co64
    final dummyMoov = _boxStr(
      'moov',
      (BytesBuilder(copy: false)
            ..add(_mvhdBox())
            ..add(_trakBox(_stcoBox([0, 0])))
            ..add(_trakBox(_co64Box([0]))))
          .toBytes(),
    );
    final mdatPayloadStart = ftyp.length + dummyMoov.length + 8;
    final realMoov = _boxStr(
      'moov',
      (BytesBuilder(copy: false)
            ..add(_mvhdBox())
            ..add(_trakBox(_stcoBox([mdatPayloadStart + 4, mdatPayloadStart + 20])))
            ..add(_trakBox(_co64Box([mdatPayloadStart + 36]))))
          .toBytes(),
    );
    expect(realMoov.length, dummyMoov.length);

    final mdatPayload = Uint8List(64);
    mdatPayload.setRange(4, 8, 'CHK1'.codeUnits);
    mdatPayload.setRange(20, 24, 'CHK2'.codeUnits);
    mdatPayload.setRange(36, 40, 'CHK3'.codeUnits);
    final mdat = _boxStr('mdat', mdatPayload);

    final src = File('${tempDir.path}/prog.m4a');
    final dst = File('${tempDir.path}/prog_tagged.m4a');
    await src.writeAsBytes(
        (BytesBuilder(copy: false)..add(ftyp)..add(realMoov)..add(mdat)).toBytes());

    final ok = await writeMp4Metadata(
      src,
      dst,
      const AudioTagMetadata(title: '稻香', artist: '周杰伦'),
    );
    expect(ok, isTrue);

    final out = await dst.readAsBytes();
    final bd = ByteData.sublistView(out);
    // 在输出文件里找 stco 与 co64，验证平移后的偏移仍精准指向 CHK1/CHK2/CHK3
    final ascii = latin1.decode(out);
    final stcoPos = ascii.indexOf('stco');
    final off1 = bd.getUint32(stcoPos + 12, Endian.big);
    final off2 = bd.getUint32(stcoPos + 16, Endian.big);
    expect(ascii.substring(off1, off1 + 4), 'CHK1');
    expect(ascii.substring(off2, off2 + 4), 'CHK2');

    final co64Pos = ascii.indexOf('co64');
    final off3 = bd.getUint64(co64Pos + 12, Endian.big);
    expect(ascii.substring(off3, off3 + 4), 'CHK3');
  });

  test('分片 MP4（tfhd base_data_offset 与 mfra/tfra）：绝对偏移同步平移', () async {
    final ftyp = _ftypBox();
    final moov = _boxStr(
      'moov',
      (BytesBuilder(copy: false)..add(_mvhdBox())..add(_trakBox(_stcoBox(const [])))).toBytes(),
    );
    final origMoofStart = ftyp.length + moov.length;
    final moof = _moofBox(baseDataOffset: origMoofStart);
    final mdat = _boxStr('mdat', Uint8List.fromList(List.filled(128, 7)));
    final mfra = _mfraBox(origMoofStart);

    final src = File('${tempDir.path}/fmp4_abs.m4a');
    final dst = File('${tempDir.path}/fmp4_abs_tagged.m4a');
    await src.writeAsBytes((BytesBuilder(copy: false)
          ..add(ftyp)
          ..add(moov)
          ..add(moof)
          ..add(mdat)
          ..add(mfra))
        .toBytes());

    final ok = await writeMp4Metadata(
      src,
      dst,
      const AudioTagMetadata(title: '花海', artist: '周杰伦'),
    );
    expect(ok, isTrue);

    final out = await dst.readAsBytes();
    final delta = out.length - (await src.length());
    expect(delta, greaterThan(0));
    final expectedNewMoofStart = origMoofStart + delta;
    final ascii = latin1.decode(out);
    expect(ascii.substring(expectedNewMoofStart + 4, expectedNewMoofStart + 8), 'moof');

    final bd = ByteData.sublistView(out);
    final tfhdPos = ascii.indexOf('tfhd');
    final newBaseOffset = bd.getUint64(tfhdPos + 12, Endian.big);
    expect(newBaseOffset, expectedNewMoofStart);

    final tfraPos = ascii.indexOf('tfra');
    // tfra(4) + vf(4) + track_id(4) + lenByte(4) + entryCount(4) + time(8) = +28
    final newTfraMoofOffset = bd.getUint64(tfraPos + 28, Endian.big);
    expect(newTfraMoofOffset, expectedNewMoofStart);
  });

  test('非 MP4 文件安全返回 false，不报错', () async {
    final src = File('${tempDir.path}/raw.flac');
    final dst = File('${tempDir.path}/raw_out.flac');
    await src.writeAsBytes([...('fLaC'.codeUnits), ...List.filled(64, 1)]);

    final ok = await writeMp4Metadata(
      src,
      dst,
      const AudioTagMetadata(title: 'A', artist: 'B'),
    );
    expect(ok, isFalse);
    expect(dst.existsSync(), isFalse);
  });

  test('hasSameAudioTail 能区分同长度不同内容的分 P 音频', () async {
    final a = File('${tempDir.path}/a.m4a');
    final b = File('${tempDir.path}/b.m4a');
    await a.writeAsBytes(List.generate(5000, (i) => i & 0xFF));
    await b.writeAsBytes(List.generate(5000, (i) => (i + 1) & 0xFF));
    expect(await hasSameAudioTail(a, b), isFalse);
  });
}
