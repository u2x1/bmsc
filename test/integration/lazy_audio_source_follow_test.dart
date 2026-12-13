@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:io';

import 'package:bmsc/audio/lazy_audio_source.dart';
import 'package:test/test.dart';

/// 下载中的响应改为从 .part 跟随读取（不再用 ReplaySubject 缓冲在内存）：
/// 验证数据正确性、取消与失败语义。服务端分块慢速发送，确保请求发生在
/// 下载进行中。
void main() {
  late Directory tempDir;
  late HttpServer server;
  late StreamSubscription<HttpRequest> serverSubscription;
  final bytes = List<int>.generate(1024 * 1024, (index) => (index * 7) % 251);
  var failAfterBytes = -1;
  Completer<void>? stallGate;
  var stallAfterBytes = -1;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('bmsc-follow-');
    failAfterBytes = -1;
    stallGate = null;
    stallAfterBytes = -1;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    serverSubscription = server.listen((request) async {
      final response = request.response;
      response.headers.contentType = ContentType('audio', 'mp4');
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.contentLength = bytes.length;
      const chunk = 32 * 1024;
      try {
        for (var offset = 0; offset < bytes.length; offset += chunk) {
          if (failAfterBytes >= 0 && offset >= failAfterBytes) {
            // 声明完整长度但提前结束：模拟 CDN 中途断流（issue #22）
            break;
          }
          if (stallAfterBytes >= 0 && offset >= stallAfterBytes) {
            // 发送部分字节后保持连接不断开也不再发数据：模拟 TCP 半开停滞（issue #28）
            await (stallGate ?? Completer<void>()).future;
          }
          response.add(bytes.sublist(offset, (offset + chunk).clamp(0, bytes.length)));
          await response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await response.close();
      } catch (_) {}
    });
  });

  tearDown(() async {
    if (stallGate != null && !stallGate!.isCompleted) {
      stallGate!.complete();
    }
    await serverSubscription.cancel();
    await server.close(force: true);
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  LazyAudioSource source() => LazyAudioSource(
        'BVfollow',
        1,
        localFile: File('${tempDir.path}/audio.m4a'),
        debugAudioUri:
            Uri.parse('http://${server.address.host}:${server.port}/a.m4s'),
        debugSkipCacheMetadata: true,
      );

  Future<List<int>> collect(Stream<List<int>> stream) async {
    final out = <int>[];
    await for (final chunk in stream) {
      out.addAll(chunk);
    }
    return out;
  }

  test('下载中的整段与中途 range 请求均读到正确字节', () async {
    final s = source();
    final full = await s.request().timeout(const Duration(seconds: 5));
    final fullBytes = collect(full.stream);
    // 等下载推进一段后再发起落在已下载区间内、跨越下载前沿的 range 请求
    await Future<void>.delayed(const Duration(milliseconds: 80));
    const start = 40 * 1024;
    const end = 900 * 1024;
    final ranged = await s.request(start, end).timeout(const Duration(seconds: 5));
    expect(ranged.offset, start);
    final rangedBytes = await collect(ranged.stream);
    expect(rangedBytes, bytes.sublist(start, end));
    expect(await fullBytes, bytes);
    await s.downloadComplete.timeout(const Duration(seconds: 5));
    expect(File('${tempDir.path}/audio.m4a').readAsBytesSync(), bytes);
  });

  test('消费方中途取消不影响下载完成与缓存', () async {
    final s = source();
    final response = await s.request().timeout(const Duration(seconds: 5));
    var received = 0;
    late StreamSubscription<List<int>> sub;
    final cancelled = Completer<void>();
    sub = response.stream.listen((chunk) {
      received += chunk.length;
      if (received >= 64 * 1024 && !cancelled.isCompleted) {
        cancelled.complete(sub.cancel());
      }
    });
    await cancelled.future.timeout(const Duration(seconds: 5));
    await s.downloadComplete.timeout(const Duration(seconds: 5));
    expect(File('${tempDir.path}/audio.m4a').readAsBytesSync(), bytes);
  });

  test('下载中途断流时跟随读取的流收到错误而非挂起', () async {
    failAfterBytes = 256 * 1024;
    final s = source();
    final response = await s.request().timeout(const Duration(seconds: 5));
    Object? error;
    try {
      await collect(response.stream).timeout(const Duration(seconds: 5));
    } on TimeoutException {
      fail('跟随读取的流在下载失败后挂起');
    } catch (e) {
      error = e;
    }
    expect(error, isNotNull);
    expect(File('${tempDir.path}/audio.m4a').existsSync(), isFalse);
  });

  test('CDN 中途静默停滞时看门狗在超时后中止下载并清理 .part（issue #28）', () async {
    final prevTimeout = LazyAudioSource.stallTimeout;
    LazyAudioSource.stallTimeout = const Duration(milliseconds: 300);
    addTearDown(() => LazyAudioSource.stallTimeout = prevTimeout);

    stallAfterBytes = 64 * 1024;
    stallGate = Completer<void>();

    final s = source();
    final response = await s.request().timeout(const Duration(seconds: 3));
    Object? streamError;
    try {
      await collect(response.stream).timeout(const Duration(seconds: 3));
    } on TimeoutException catch (e) {
      streamError = e;
    } catch (e) {
      streamError = e;
    }
    expect(streamError, isA<TimeoutException>());

    Object? downloadError;
    try {
      await s.downloadComplete.timeout(const Duration(seconds: 3));
    } catch (e) {
      downloadError = e;
    }
    expect(downloadError, isA<TimeoutException>());
    expect(File('${tempDir.path}/audio.m4a').existsSync(), isFalse);
    expect(File('${tempDir.path}/audio.m4a.part').existsSync(), isFalse);

    // 解除服务端停滞后，新源应可完整下载
    stallAfterBytes = -1;
    stallGate!.complete();
    final fresh = source();
    final freshResp = await fresh.request().timeout(const Duration(seconds: 5));
    expect(await collect(freshResp.stream), bytes);
    await fresh.downloadComplete.timeout(const Duration(seconds: 5));
    expect(File('${tempDir.path}/audio.m4a').readAsBytesSync(), bytes);
  });

  test('下载停顿期间命中已落盘区间的请求立即响应，不必等待下一块 CDN 数据', () async {
    stallAfterBytes = 128 * 1024;
    stallGate = Completer<void>();

    final s = source();
    final first = await s.request().timeout(const Duration(seconds: 3));
    final firstSub = first.stream.listen((_) {});
    addTearDown(firstSub.cancel);

    // 等前 128KB 落盘并进入停顿
    await Future<void>.delayed(const Duration(milliseconds: 120));

    // 此时 CDN 不再发送任何新块，落在已落盘区间内的请求也应立即可读
    final sw = Stopwatch()..start();
    final cachedRange =
        await s.request(0, 64 * 1024).timeout(const Duration(milliseconds: 500));
    final data = await collect(cachedRange.stream)
        .timeout(const Duration(milliseconds: 500));
    sw.stop();

    expect(data, bytes.sublist(0, 64 * 1024));
    expect(sw.elapsedMilliseconds, lessThan(500));

    // 放行剩余下载，正常收尾
    stallAfterBytes = -1;
    stallGate!.complete();
    await s.downloadComplete.timeout(const Duration(seconds: 5));
  });
}
