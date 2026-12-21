import 'dart:io';

import 'package:bmsc/util/audio_download.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

import '../helpers/fake_http_adapter.dart';

void main() {
  late File file;
  late FakeHttpAdapter adapter;
  late Dio dio;
  late CancelToken cancelToken;
  const primary = 'https://primary.example/audio';
  const backup = 'https://backup.example/backup';

  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('bmsc-download-');
    file = File('${dir.path}/test.m4a.temp');
    adapter = FakeHttpAdapter();
    dio = Dio()..httpClientAdapter = adapter;
    cancelToken = CancelToken();
  });

  tearDown(() async {
    dio.close(force: true);
    await file.parent.delete(recursive: true);
  });

  Future<void> download({
    List<String> urls = const [primary, backup],
    void Function(double)? onProgress,
  }) =>
      downloadAudioToFile(
        dio: dio,
        urls: urls,
        file: file,
        cancelToken: cancelToken,
        onProgress: onProgress ?? (_) {},
      );

  test('主地址 403 后使用备用地址，保留续传偏移并去重', () async {
    await file.writeAsString('abc');
    adapter.onPath(primary, {'status': 403, 'body': 'denied'});
    adapter.onPath(backup, {
      'status': 206,
      'body': 'def',
      'headers': {
        'content-range': ['bytes 3-5/6']
      },
    });
    final progress = <double>[];
    await download(
        urls: ['', primary, primary, backup], onProgress: progress.add);
    expect(adapter.requests.map((r) => r.uri.host),
        ['primary.example', 'backup.example']);
    expect(adapter.requests.map((r) => r.headers['Range']),
        everyElement('bytes=3-'));
    expect(await file.readAsString(), 'abcdef');
    expect(progress.last, 1);
  });

  test('PCDN 后置，首选节点成功后不请求其他地址', () async {
    adapter.onPath(backup, {'body': 'complete'});
    await download(urls: ['https://xy1.mcdn.bilivideo.cn/audio', backup]);
    expect(adapter.requests.single.uri.toString(), backup);
    expect(await file.readAsString(), 'complete');
  });

  test('响应正常结束但内容截断，按实际落盘位置从备用地址续传', () async {
    adapter.onPath(primary, {
      'body': 'abc',
      'headers': {
        'content-length': ['6']
      },
    });
    adapter.onPath(backup, {
      'status': 206,
      'body': 'def',
      'headers': {
        'content-range': ['bytes 3-5/6']
      },
    });
    await download();
    expect(adapter.requests.last.headers['Range'], 'bytes=3-');
    expect(await file.readAsString(), 'abcdef');
  });

  test('错误的 206 起点不拼接，备用节点忽略 Range 时覆盖临时文件', () async {
    await file.writeAsString('abc');
    adapter.onPath(primary, {
      'status': 206,
      'body': 'xyz',
      'headers': {
        'content-range': ['bytes 0-2/3']
      },
    });
    adapter.onPath(backup, {'body': 'new'});
    await download();
    expect(adapter.requests.last.headers['Range'], 'bytes=3-');
    expect(await file.readAsString(), 'new');
  });

  test('416 不能证明临时文件完整，去掉 Range 重发，错误页不落盘', () async {
    await file.writeAsString('old');
    adapter.onPathSequence(primary, [
      {'status': 416, 'body': 'invalid range'},
      {'body': 'new audio'},
    ]);
    await download();
    expect(adapter.requests.map((r) => r.headers['Range']), ['bytes=3-', null]);
    expect(await file.readAsString(), 'new audio');
  });

  test('全部节点失败后保留临时文件并抛错', () async {
    await file.writeAsString('abc');
    adapter.fallback = {'status': 503, 'body': 'unavailable'};
    await expectLater(download(), throwsA(isA<DioException>()));
    expect(adapter.requests, hasLength(2));
    expect(await file.readAsString(), 'abc');
  });

  test('暂停不触发备用节点请求', () async {
    adapter.onPath(primary, {
      'body': 'abc',
      'headers': {
        'content-length': ['6']
      },
    });
    await expectLater(
      download(onProgress: (_) => cancelToken.cancel('paused')),
      throwsA(isA<DioException>()
          .having((e) => e.type, 'type', DioExceptionType.cancel)),
    );
    expect(adapter.requests, hasLength(1));
    expect(await file.readAsString(), 'abc');
  });
}
