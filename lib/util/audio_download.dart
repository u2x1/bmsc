import 'dart:async';
import 'dart:io';

import 'package:bmsc/util/audio_cdn.dart';
import 'package:bmsc/util/download_range_plan.dart';
import 'package:dio/dio.dart';

/// 同一音质的主、备用地址可共享临时文件。每次重试都从实际落盘位置
/// 续传，不跨音质拼接，也不把暂停、取消或磁盘写入错误当成节点故障。
Future<void> downloadAudioToFile({
  required Dio dio,
  required Iterable<String> urls,
  required File file,
  required CancelToken cancelToken,
  required void Function(double progress) onProgress,
}) async {
  final candidates = orderCdnCandidates(urls);
  if (candidates.isEmpty) throw Exception('未获取到可用的音频地址，请稍后重试');

  for (final uri in candidates) {
    if (cancelToken.isCancelled) throw cancelToken.cancelError!;
    final attempt = CancelToken();
    unawaited(cancelToken.whenCancel.then((error) {
      if (!attempt.isCancelled) attempt.cancel(error.error);
    }));
    try {
      await _downloadFrom(dio, uri, file, attempt, onProgress);
      return;
    } catch (e) {
      // 包括响应头已到、首块数据一直未到的情况，切换节点前中止旧请求。
      if (!attempt.isCancelled) attempt.cancel();
      if (cancelToken.isCancelled) throw cancelToken.cancelError!;
      if (uri == candidates.last ||
          e is FileSystemException ||
          (e is DioException && CancelToken.isCancel(e)) ||
          (e is! IOException &&
              e is! DioException &&
              e is! TimeoutException &&
              e is! FormatException)) {
        rethrow;
      }
    }
  }
}

Future<void> _downloadFrom(
  Dio dio,
  Uri uri,
  File file,
  CancelToken token,
  void Function(double progress) onProgress,
) async {
  var start = await file.exists() ? await file.length() : 0;
  while (true) {
    final response = await dio.getUri<ResponseBody>(
      uri,
      cancelToken: token,
      options: Options(
        headers: {if (start > 0) 'Range': 'bytes=$start-'},
        responseType: ResponseType.stream,
        receiveTimeout: const Duration(seconds: 15),
        receiveDataWhenStatusError: false,
        validateStatus: (status) =>
            status == 200 || status == 206 || (start > 0 && status == 416),
      ),
    );
    final body = response.data!.stream;
    final plan = resolveDownloadRangePlan(
      startBytes: start,
      statusCode: response.statusCode,
      contentRange: response.headers.value('content-range'),
      contentLength: response.headers.value('content-length'),
    );

    if (response.statusCode == 416) {
      unawaited(body.drain<void>().catchError((_) {}));
      if (plan.mode == DownloadRangeMode.finalize) return;
      // 保留原文件直到全量请求成功，绝不将 416 的错误页写入音频。
      start = 0;
      continue;
    }

    final resume = plan.mode == DownloadRangeMode.resume;
    final total = plan.totalBytes;
    var received = resume ? start : 0;
    final output =
        await file.open(mode: resume ? FileMode.append : FileMode.write);
    try {
      await for (final chunk in body.timeout(const Duration(seconds: 60))) {
        if (token.isCancelled) throw token.cancelError!;
        if (total >= 0 && received + chunk.length > total) {
          throw const HttpException('音频数据超过声明长度');
        }
        await output.writeFrom(chunk);
        received += chunk.length;
        if (total > 0) onProgress(received / total);
      }
    } finally {
      await output.close();
    }

    if (received == 0 || (total >= 0 && received != total)) {
      throw HttpException('音频下载不完整，已接收 $received 字节，预期 $total 字节');
    }
    return;
  }
}
