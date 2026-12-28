// copy from just_audio source code
// ignore_for_file: experimental_member_use
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:async/async.dart';
import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:bmsc/database_manager.dart';
import 'package:bmsc/service/bilibili_service.dart';
import 'package:bmsc/util/audio_cdn.dart';
import 'package:bmsc/util/logger.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';
import 'package:rxdart/rxdart.dart';

final _logger = LoggerUtils.getLogger('LazyAudioSource');

/// This is an experimental audio source that caches the audio while it is being
/// downloaded and played. It is not supported on platforms that do not provide
/// access to the file system (e.g. web).
class LazyAudioSource extends StreamAudioSource {
  Future<HttpClientResponse>? _response;
  final String bvid;
  final int cid;
  final AsyncMemoizer<Uri> _uriMemoizer = AsyncMemoizer();

  /// 与 [uri] 同次解析得到的其余候选地址（backup_url），主地址连接失败时
  /// 依次回退
  List<Uri> _fallbackUris = const [];

  /// 建连超时：PCDN 节点失联时 TCP 可能长时间无响应，HttpClient 默认
  /// 不超时，表现为一直加载、点了没反应
  static const connectTimeout = Duration(seconds: 8);

  /// 建连后等待响应头的超时
  static const responseHeaderTimeout = Duration(seconds: 12);

  /// 响应体分块停滞超时：CDN TCP 半开/无数据流时 HttpClientResponse 不会
  /// 主动报错，若不中止，播放器重试请求只会一直挂在 _requests 中直到
  /// Source error（#28）
  @visibleForTesting
  static Duration stallTimeout = const Duration(seconds: 15);
  final Future<File> localFile;
  int _progress = 0;
  final bool isLocal;

  /// 本地 HTTP 断流测试注入点；生产环境始终为 null/false。
  @visibleForTesting
  final Uri? debugAudioUri;
  @visibleForTesting
  final bool debugSkipCacheMetadata;

  /// 与 [debugAudioUri] 配套的备用地址注入点
  @visibleForTesting
  final List<Uri> debugFallbackUris;

  final _requests = <_StreamingByteRangeRequest>[];
  final _downloadProgressSubject = BehaviorSubject<double>();
  bool _downloading = false;

  /// 实际解析选中的音频流音质 id（B 站 dash.audio[].id），未解析前为 null。
  int? qualityId;

  /// 实验：iOS 上把未缓存内容以「直播流」形式喂给 AVPlayer（200 chunked，
  /// 无 Content-Length/Content-Range）。
  ///
  /// ⚠️ 真机实测（iPhone, iOS 27）该模式不可播：AVPlayer 对 localhost
  ///  chunked 无界流始终不开播（进度恒 0），下载虽在后台完成（产生缓存），
  /// 播放却永久卡住。已默认关闭——未缓存内容改走与缓存文件完全一致的
  /// 渐进式响应（正确 MIME + 长度 + range），由 DarwinLoadControl 的
  /// 3 秒前向缓冲控制开播延迟。保留开关仅供后续排查参考。
  static bool liveStreamExperimentEnabled = false;

  /// 直播流模式的最大文件体积。直播流模式下 AVPlayer 只超前消费前向
  /// 缓冲（3s），其余已下载数据全部堆在代理的内存缓冲
  ///（_InProgressCacheResponse 的 ReplaySubject）里，峰值 ≈ 文件大小
  /// × 并发流数。超过阈值（如 Hi-Res 大文件）回退为带长度 + range 的
  /// 渐进式响应，由 DarwinLoadControl 的 3 秒前向缓冲控制开播延迟，
  /// 以开播延迟换取内存峰值上限，避免触发 jetsam。
  static int liveStreamMaxBytes = 32 * 1024 * 1024;

  /// iOS 开播加速：对外宣告的资源长度上限。真机实测（日志佐证）：
  /// AVPlayer 对 localhost 渐进式 MP4 一律吞完整资源才 readyToPlay，
  /// preferredForwardBufferDuration / preferredPeakBitRate 均无效
  ///（76MB 文件播前等 ~12s 全量下载）。既然它按宣告长度全量吞，就把
  /// 宣告长度截断为前 N MB——moov 前置时长信息完整，吞 N MB 即开播；
  /// 后台下载完成后由 AudioService 换入完整文件源，恢复真实长度与
  /// 全程拖动。仅对 moov 前置内容启用（moov 在尾部时截断会让
  /// AVPlayer 找不到 moov，回退为不截断）。
  static int advertisedLengthCapBytes = 4 * 1024 * 1024;

  /// 本次下载是否以直播流形式服务。响应头到达后按文件体积决定
  ///（见 _fetch），决定后本次下载内保持不变。
  bool _serveAsLiveStream = false;

  static bool _shouldServeAsLiveStream(int? sourceLength) =>
      Platform.isIOS &&
      liveStreamExperimentEnabled &&
      (sourceLength == null || sourceLength <= liveStreamMaxBytes);

  /// 下载完整结束（.part 已改名为主文件、元数据已落库）时完成；
  /// 下载失败/被取消时以错误完成。不能用 downloadProgressStream 的
  /// 1.0 事件代替：该事件在最后一个数据块回调中同步发出，早于 onDone
  /// 中的 renameSync——此时监听者检查主文件必然不存在（microtask
  /// 时序竞态，已实测复现）。
  final _downloadCompleteCompleter = Completer<void>();
  Future<void> get downloadComplete => _downloadCompleteCompleter.future;

  /// 全局下载互斥：同一 bvid:cid 同时只允许一个实例下载。重复源（收藏夹
  /// 中同一视频出现两次、看门狗克隆与解析撞车等）若并发写同一
  /// .part，内容互相污染，且先完成的 onDone 改名后后者 rename 必炸
  ///（真机 SEVERE 日志实证）。键用 bvid:cid 而非文件路径：路径需要
  /// await 才能得到，无法保证「检查+占位」的原子性。
  static final Map<String, Future<void>> _inflightDownloads = {};

  String get _downloadKey => '$bvid:$cid';

  StreamSubscription<List<int>>? _subscription;
  HttpClient? _httpClient;
  IOSink? _sink;
  Timer? _stallTimer;
  /// 首块落地后就绪：收到新的代理请求时立即尝试派发，不必干等下一块 CDN 数据
  void Function()? _drainPendingRequests;
  /// 当前这次下载的落盘进度；跟随读取的响应流据此从 .part 读数据
  _DownloadTail? _tail;

  /// Creates a [LockCachingAudioSource] to that provides [uri] to the player
  /// while simultaneously caching it to [file]. If no cache file is
  /// supplied, just_audio will allocate a cache file internally.
  ///
  /// If headers are set, just_audio will create a cleartext local HTTP proxy on
  /// your device to forward HTTP requests with headers included.
  LazyAudioSource(
    this.bvid,
    this.cid, {
    File? localFile,
    super.tag,
    this.debugAudioUri,
    this.debugSkipCacheMetadata = false,
    this.debugFallbackUris = const [],
  })  : localFile = localFile != null
            ? Future.value(localFile)
            : DatabaseManager.prepareFileForCaching(bvid, cid),
        isLocal = localFile != null {
    // 避免 downloadComplete 在无监听者时以错误完成触发 unhandled error
    _downloadCompleteCompleter.future.ignore();
    _init();
  }

  Future<Uri> get uri async {
    return await _uriMemoizer.runOnce(() async {
      final service = await BilibiliService.instance;
      final audio = await service.getAudio(bvid, cid);
      final first = audio?.firstOrNull;
      if (first == null) {
        // 不要把空串交给 HttpClient：会抛出无上下文的
        // 「No host specified in URI」，掩盖真实原因（多为 playurl 风控）
        throw Exception('无法解析音频地址：B 站接口未返回可播放流（可能触发风控，请稍后重试）');
      }
      qualityId = first.id;
      final ordered = orderCdnCandidates(
          [first.baseUrl, ...first.backupUrl].where((u) => u.isNotEmpty));
      if (ordered.isEmpty) throw Exception('无法解析音频地址：没有有效的 CDN 地址');
      _fallbackUris = ordered.skip(1).toList();
      return ordered.first;
    });
  }

  /// 依次尝试候选地址直到拿到响应头；只回退连接层失败（拒绝、重置、
  /// 超时、TLS），HTTP 状态码交给调用方处理
  Future<(Uri, HttpClientResponse)> _openFirstReachable(HttpClient client,
      List<Uri> candidates, Map<String, String>? headers) async {
    Object? lastError;
    StackTrace? lastStack;
    for (final candidate in candidates) {
      try {
        final request = await _getUrl(client, candidate, headers: headers);
        final response = await request.close().timeout(responseHeaderTimeout);
        return (candidate, response);
      } on Object catch (e, st) {
        if (e is! IOException && e is! TimeoutException) rethrow;
        _logger.warning('[$bvid:$cid] fetch: ${candidate.host} failed: $e');
        lastError = e;
        lastStack = st;
      }
    }
    Error.throwWithStackTrace(lastError!, lastStack!);
  }

  Future<void> _init() async {
    final file = await localFile;
    if (file.existsSync()) {
      _downloadProgressSubject.add(1.0);
      if (!_downloadCompleteCompleter.isCompleted) {
        _downloadCompleteCompleter.complete();
      }
    } else {
      _downloadProgressSubject.add(0.0);
    }
  }

  /// Returns a [UriAudioSource] resolving directly to the cache file if it
  /// exists, otherwise returns `this`. This can be
  Future<IndexedAudioSource> resolve() async {
    final file = await localFile;
    return await file.exists() ? AudioSource.uri(Uri.file(file.path)) : this;
  }

  /// Emits the current download progress as a double value from 0.0 (nothing
  /// downloaded) to 1.0 (download complete).
  Stream<double> get downloadProgressStream => _downloadProgressSubject.stream;

  /// Removes the underlying cache files. It is an error to clear the cache
  /// while a download is in progress.
  Future<void> clearCache() async {
    if (_downloading) {
      throw Exception("Cannot clear cache while download is in progress");
    }
    _response = null;
    // 主文件 + .mime + .part 一并删除
    await DatabaseManager.deleteCacheFiles((await localFile).path);
    _progress = 0;
    _downloadProgressSubject.add(0.0);
  }

  /// 取消进行中的下载并清理半成品（.part、内存缓冲、挂起请求）。
  /// 用于播放中切换音质等需要立即废弃当前下载的场景：旧下载若不取消，
  /// 会与新源的下载写同一 .part 路径，内容互相污染。调用后可通过
  /// request() 重新开始下载（downloadComplete 已完成，不会再次触发）。
  Future<void> cancelDownload() async {
    if (!_downloading) return;
    _downloading = false;
    _stallTimer?.cancel();
    _stallTimer = null;
    _drainPendingRequests = null;
    final subscription = _subscription;
    _subscription = null;
    // 先强关底层 socket 解除可能卡住的读流，再设超时上限取消订阅/关文件，
    // 避免停滞连接阻塞切换音质与恢复流程
    try {
      _httpClient?.close(force: true);
    } catch (_) {}
    _httpClient = null;
    try {
      await subscription?.cancel().timeout(const Duration(seconds: 2));
    } catch (_) {}
    try {
      await _sink?.flush().timeout(const Duration(seconds: 2));
      await _sink?.close().timeout(const Duration(seconds: 2));
    } catch (_) {}
    _sink = null;
    for (final req in _requests) {
      req.fail(Exception('download cancelled'));
    }
    _requests.clear();
    _tail?.fail(Exception('download cancelled'), StackTrace.current);
    _tail = null;
    try {
      final part = await _partialCacheFile;
      if (part.existsSync()) await part.delete();
    } catch (_) {}
    // onDone 可能在 await 窗口内已完整跑完（rename + 落库 + completer
    // 成功完成）：此时缓存实际已成功，不能把进度重置为 0。
    if (!_downloadCompleteCompleter.isCompleted) {
      _progress = 0;
      _downloadProgressSubject.add(0.0);
    }
    _response = null;
    if (identical(_inflightDownloads[_downloadKey], downloadComplete)) {
      _inflightDownloads.remove(_downloadKey);
    }
    if (!_downloadCompleteCompleter.isCompleted) {
      _downloadCompleteCompleter.completeError(Exception('download cancelled'));
    }
  }

  Future<File> get _partialCacheFile async =>
      File('${(await localFile).path}.part');

  /// We use this to record the original content type of the downloaded audio.
  /// NOTE: We could instead rely on the cache file extension, but the original
  /// URL might not provide a correct extension. As a fallback, we could map the
  /// MIME type to an extension but we will need a complete dictionary.
  Future<File> get _mimeFile async => File('${(await localFile).path}.mime');

  /// B 站音频响应常为 application/octet-stream（或缺失），Android 上
  /// ExoPlayer 会探测格式，但 iOS AVPlayer 见 octet-stream 直接拒绝解码。
  /// 按 URL 扩展名推断真实音频类型，兼容两端。
  static String sniffMimeFromUri(Uri uri, [String fallback = 'audio/mpeg']) {
    final path = uri.path.toLowerCase();
    if (path.endsWith('.m4s') ||
        path.endsWith('.m4a') ||
        path.endsWith('.mp4')) {
      return 'audio/mp4';
    }
    if (path.endsWith('.aac') || path.endsWith('.adts')) {
      return 'audio/aac';
    }
    if (path.endsWith('.flac')) {
      return 'audio/flac';
    }
    if (path.endsWith('.ogg') || path.endsWith('.oga')) {
      return 'audio/ogg';
    }
    if (path.endsWith('.wav')) {
      return 'audio/wav';
    }
    return fallback;
  }

  /// 按文件头魔数嗅探真实音频格式。B 站 CDN 的 URL 通常无扩展名且
  /// Content-Type 为 application/octet-stream，只能按内容判断：
  /// B 站音频实际是 fMP4（开头为 ftyp box）。若响应头被错标为
  /// audio/mpeg，AVPlayer 会用 MP3 解析器扫全文件，拖到快下完才开播。
  static String? sniffMimeFromBytes(List<int> header) {
    if (header.length < 12) return null;
    bool eq(int i, int c) => header[i] == c;
    // ftyp box（MP4/M4A/m4s）：第 4-7 字节为 'ftyp'
    if (eq(4, 0x66) && eq(5, 0x74) && eq(6, 0x79) && eq(7, 0x70)) {
      return 'audio/mp4';
    }
    // styp box（DASH 分片开头）：同为 fMP4 结构
    if (eq(4, 0x73) && eq(5, 0x74) && eq(6, 0x79) && eq(7, 0x70)) {
      return 'audio/mp4';
    }
    // 'ID3' 标签或 MP3 帧同步字（0xFFEx）
    if (eq(0, 0x49) && eq(1, 0x44) && eq(2, 0x33)) return 'audio/mpeg';
    if (eq(0, 0xFF) && (header[1] & 0xE0) == 0xE0) return 'audio/mpeg';
    // 'OggS'
    if (eq(0, 0x4F) && eq(1, 0x67) && eq(2, 0x67) && eq(3, 0x53)) {
      return 'audio/ogg';
    }
    // 'fLaC'
    if (eq(0, 0x66) && eq(1, 0x4C) && eq(2, 0x61) && eq(3, 0x43)) {
      return 'audio/flac';
    }
    // 'RIFF'....'WAVE'
    if (eq(0, 0x52) &&
        eq(1, 0x49) &&
        eq(2, 0x46) &&
        eq(3, 0x46) &&
        eq(8, 0x57) &&
        eq(9, 0x41) &&
        eq(10, 0x56) &&
        eq(11, 0x45)) {
      return 'audio/wav';
    }
    return null;
  }

  static String sanitizeMime(String mime, [String fallback = 'audio/mpeg']) {
    if (mime == 'application/octet-stream') {
      return fallback;
    }
    if (mime.isEmpty || !mime.contains('/')) {
      return fallback;
    }
    return mime;
  }

  Future<String> _readCachedMimeType() async {
    // 内容魔数最权威：旧缓存的 .mime 可能是 octet-stream 或错误的
    // audio/mpeg（实际内容为 fMP4）。
    try {
      final raf = await (await localFile).open();
      final header = await raf.read(12);
      await raf.close();
      final sniffed = sniffMimeFromBytes(header);
      if (sniffed != null) return sniffed;
    } catch (_) {
      // 文件不可读时回退到 .mime 记录
    }
    final file = await _mimeFile;
    if (file.existsSync()) {
      return sanitizeMime(await file.readAsString());
    }
    return 'audio/mpeg';
  }

  /// Start downloading the whole audio file to the cache and fulfill byte-range
  /// requests during the download. There are 3 scenarios:
  ///
  /// 1. If the byte range request falls entirely within the cache region, it is
  /// fulfilled from the cache.
  /// 2. If the byte range request overlaps the cached region, the first part is
  /// fulfilled from the cache, and the region beyond the cache is fulfilled
  /// from a memory buffer of the downloaded data.
  /// 3. If the byte range request is entirely outside the cached region, a
  /// separate HTTP request is made to fulfill it while the download of the
  /// entire file continues in parallel.
  Future<HttpClientResponse> _fetch() async {
    final sw = Stopwatch()..start();
    _logger.info('[$bvid:$cid] fetch: start');
    _downloading = true;
    final partialCacheFile = await _partialCacheFile;
    final localFile = await this.localFile;

    File getEffectiveCacheFile() =>
        partialCacheFile.existsSync() ? partialCacheFile : localFile;

    var uri = debugAudioUri ?? await this.uri;
    _logger.info('[$bvid:$cid] fetch: playurl resolved (${sw.elapsed})');
    final headers = debugAudioUri != null
        ? null
        : (await BilibiliService.instance).headers;

    final httpClient = _httpClient = HttpClient()
      ..connectionTimeout = connectTimeout;
    HttpClientRequest httpRequest;
    HttpClientResponse response;
    try {
      (uri, response) = await _openFirstReachable(httpClient,
          [
        uri,
        ...(debugAudioUri != null ? debugFallbackUris : _fallbackUris)
      ], headers);
    } catch (_) {
      httpClient.close(force: true);
      rethrow;
    }
    _logger.info(
        '[$bvid:$cid] fetch: CDN response ${response.statusCode} (${sw.elapsed})');
    // B 站 playurl 的 baseUrl/backup 均有有效期（TTL 几小时），过期后可能返回
    // 403（防盗链）或 404（URL 失效）。二者都需重新解析音频源重试，并对
    // backupUrl 兜底——否则「播放中切歌/缓存后播放」会直接 HTTP 错误失败。
    if (response.statusCode == 403 || response.statusCode == 404) {
      await response.drain<void>();
      final service = await BilibiliService.instance;
      final audio = await service.getAudio(bvid, cid);
      final candidates = audio ?? <dynamic>[];
      // 新解析结果按正规 CDN 优先、PCDN 后置排序；记录每个候选对应的音质
      // id，重试落到其他音质流时同步更正 qualityId。
      final retryCandidates = <({Uri url, int id})>[
        for (final a in candidates)
          for (final u in orderCdnCandidates([
            if (a.baseUrl.isNotEmpty) a.baseUrl as String,
            ...?((a.backupUrl as List?)?.whereType<String>()),
          ]))
            (url: u, id: a.id as int),
      ];
      Uri? retried;
      for (final c in retryCandidates) {
        if (c.url == uri) continue;
        try {
          httpRequest = await _getUrl(httpClient, c.url, headers: headers);
          response = await httpRequest.close().timeout(responseHeaderTimeout);
        } on Object catch (e) {
          if (e is! IOException && e is! TimeoutException) rethrow;
          _logger
              .warning('[$bvid:$cid] fetch retry: ${c.url.host} failed: $e');
          continue;
        }
        if (response.statusCode == 200 || response.statusCode == 206) {
          retried = c.url;
          uri = c.url;
          qualityId = c.id;
          break;
        }
        await response.drain<void>();
      }
      if (retried == null && retryCandidates.isNotEmpty) {
        // 所有候选均未拿到 200/206：再尝试首个候选，异常或非 2xx 交给下方统一报错
        uri = retryCandidates.first.url;
        try {
          httpRequest = await _getUrl(httpClient, uri, headers: headers);
          response = await httpRequest.close().timeout(responseHeaderTimeout);
          if (response.statusCode != 200 && response.statusCode != 206) {
            await response.drain<void>();
          }
        } catch (_) {
          httpClient.close(force: true);
          rethrow;
        }
      }
    }
    if (response.statusCode != 200 && response.statusCode != 206) {
      httpClient.close();
      throw Exception('HTTP Status Error: ${response.statusCode}');
    }
    (await _partialCacheFile).createSync(recursive: true);
    // _sink 由 onDone / failDownload / cancelDownload 负责关闭
    // ignore: close_sinks
    final sink = _sink = (await _partialCacheFile).openWrite();
    final sourceLength =
        response.contentLength == -1 ? null : response.contentLength;
    // 响应头到达后按文件体积决定本次下载是否以直播流形式服务
    _serveAsLiveStream = _shouldServeAsLiveStream(sourceLength);
    final rawMimeType = response.headers.contentType.toString();
    // iOS AVPlayer 不认 octet-stream：优先按 URL 扩展名推断；URL 无扩展名
    // 时留空，待首个数据块到达后按文件头魔数嗅探（B 站 CDN URL 通常无
    // 扩展名，实际内容为 fMP4）。
    var mimeType = sanitizeMime(rawMimeType, sniffMimeFromUri(uri, ''));
    final acceptRanges = response.headers.value(HttpHeaders.acceptRangesHeader);
    final originSupportsRangeRequests =
        acceptRanges != null && acceptRanges != 'none';
    final tail = _tail = _DownloadTail();
    late StreamSubscription<List<int>> subscription;
    var percentProgress = 0;
    void updateProgress(int newPercentProgress) {
      if (newPercentProgress != percentProgress) {
        percentProgress = newPercentProgress;
        _downloadProgressSubject.add(percentProgress / 100);
      }
    }

    _progress = 0;

    /// 实际宣告的截断长度：静态上限 advertisedLengthCapBytes，且至少覆盖
    /// 约 45s 可播时长（按 tag 时长与真实大小折算码率）——否则慢网络下
    /// AVPlayer 播完宣告的数据而完整下载未竟，item 会提前结束或卡死
    ///（如 Hi-Res：4MB 仅约 16s，下载需 >5MB/s 才能赶在播完前完成）。
    /// 普通 192K 文件 4MB 已覆盖约 170s，行为不变。
    int advertisedLengthCap(int realLength) {
      var cap = advertisedLengthCapBytes;
      final t = tag;
      final duration = t is MediaItem ? t.duration : null;
      final seconds = duration?.inSeconds ?? 0;
      if (seconds > 45) {
        final bytesFor45s = realLength * 45 ~/ seconds;
        if (bytesFor45s > cap) cap = bytesFor45s;
      }
      return min(cap, realLength);
    }

    // iOS 截断宣告的 moov 位置探测：逐个数据块走过顶层 box，
    // moov 先于 mdat 出现才允许截断宣告（见 advertisedLengthCapBytes）。
    final moovProbe = BytesBuilder(copy: false);
    var moovFront = false;
    var moovTail = false;
    void probeMoovPosition(List<int> data) {
      if (moovFront || moovTail) return;
      moovProbe.add(data);
      final bytes = moovProbe.toBytes();
      final bd = ByteData.sublistView(bytes);
      var offset = 0;
      while (offset + 8 <= bytes.length) {
        final size32 = bd.getUint32(offset);
        final type =
            String.fromCharCodes(bytes.sublist(offset + 4, offset + 8));
        if (type == 'moov') {
          moovFront = true;
          final real = sourceLength;
          if (real != null && real > advertisedLengthCapBytes) {
            _logger.info('[$bvid:$cid] moov front: advertising length cap '
                '${advertisedLengthCap(real)}/$real');
          }
          return;
        }
        if (type == 'mdat') {
          moovTail = true;
          return;
        }
        int advance;
        if (size32 == 1) {
          if (offset + 16 > bytes.length) return;
          advance = bd.getUint64(offset + 8);
        } else if (size32 == 0) {
          return; // box 延伸至 EOF，无法继续扫描
        } else {
          advance = size32;
        }
        if (advance < 8) return;
        offset += advance;
      }
      // 1MB 内未见到 moov/mdat：保守按 moov 在尾部处理，不做截断
      if (moovProbe.length > 1024 * 1024) moovTail = true;
    }

    /// 对客户端（AVPlayer）宣告的资源长度：moov 前置的大文件截断为
    /// advertisedLengthCap(real)，使其吞 N MB 即开播；其余情况如实。
    int? advertisedSourceLength() {
      final real = sourceLength;
      if (Platform.isIOS &&
          moovFront &&
          real != null &&
          real > advertisedLengthCapBytes) {
        return advertisedLengthCap(real);
      }
      return real;
    }

    var failed = false;
    Future<void> failDownload(Object error, StackTrace stackTrace) async {
      if (failed) return;
      failed = true;
      _stallTimer?.cancel();
      _stallTimer = null;
      _drainPendingRequests = null;
      try {
        await _sink?.flush().timeout(const Duration(seconds: 2));
        await _sink?.close().timeout(const Duration(seconds: 2));
      } catch (_) {}
      _sink = null;
      _subscription = null;
      try {
        httpClient.close(force: true);
      } catch (_) {}
      if (identical(_httpClient, httpClient)) _httpClient = null;
      try {
        final part = await _partialCacheFile;
        if (part.existsSync()) await part.delete();
      } catch (_) {}
      // 允许后续 fresh source 重启下载，并结束所有等待者，避免挂死。
      _response = null;
      for (final req in _requests) {
        req.fail(error, stackTrace);
      }
      _requests.clear();
      tail.fail(error, stackTrace);
      _downloading = false;
      if (identical(_inflightDownloads[_downloadKey], downloadComplete)) {
        _inflightDownloads.remove(_downloadKey);
      }
      if (!_downloadCompleteCompleter.isCompleted) {
        _downloadCompleteCompleter.completeError(error, stackTrace);
      }
    }

    void resetStallTimer() {
      _stallTimer?.cancel();
      if (!_downloading || failed) return;
      _stallTimer = Timer(stallTimeout, () {
        if (!_downloading || failed) return;
        final error = TimeoutException(
            'download stalled: no data for ${stallTimeout.inSeconds}s');
        _logger.warning('[$bvid:$cid] $error');
        final sub = _subscription;
        _subscription = null;
        // 先调用 failDownload 同步置位 failed=true，避免强关 socket 触发
        // onError 的 HttpException 抢先覆盖真实的 TimeoutException
        unawaited(failDownload(error, StackTrace.current));
        try {
          httpClient.close(force: true);
        } catch (_) {}
        unawaited(sub
            ?.cancel()
            .timeout(const Duration(seconds: 2))
            .catchError((_) {}));
      });
    }

    void drainPendingRequests() {
      if (_requests.isEmpty || failed) return;
      final readyRequests = _requests
          .where((request) =>
              !originSupportsRangeRequests ||
              request.start == null ||
              (request.start!) < _progress)
          .toList();
      // Process any requests that start within the cache.
      for (var request in readyRequests) {
        _requests.remove(request);
        int? start, end;
        if (originSupportsRangeRequests) {
          start = request.start;
          end = request.end;
        } else {
          // If the origin doesn't support range requests, the proxy should also
          // ignore range requests and instead serve a complete 200 response
          // which the client (AV or exo player) should know how to deal with.
        }
        final effectiveStart = start ?? 0;
        // 直播流模式：始终向文件尾流式输出，但响应头不携带长度/偏移，
        // 客户端（AVPlayer）按无界直播流处理；
        // 渐进式模式：对外宣告的长度可能被截断（见 advertisedLengthCapBytes），
        // 数据服务范围同步钳制在宣告长度内（宣告范围内的数据随下载按序到达）。
        final advertised = advertisedSourceLength();
        var effectiveEnd =
            _serveAsLiveStream ? sourceLength : (end ?? advertised);
        if (!_serveAsLiveStream &&
            effectiveEnd != null &&
            advertised != null &&
            effectiveEnd > advertised) {
          effectiveEnd = advertised;
        }
        // 未下载到的部分不再缓冲在内存（原 ReplaySubject 会把整段数据
        // 留在内存直到音频源销毁：每首播过的歌常驻一个文件大小，每次
        // 拖动再叠加一份，数小时的合集视频可达数百 MB 被系统杀进程）；
        // 下载期间统一走 _followDownload（按块开关句柄），避免 openRead
        // 长期持有 .part 句柄导致 Windows 改名失败（sharing violation）。
        final responseStream = _followDownload(
            tail, getEffectiveCacheFile, effectiveStart, effectiveEnd);
        if (_serveAsLiveStream) {
          request.complete(StreamAudioResponse(
            rangeRequestsSupported: false,
            sourceLength: null,
            contentLength: null,
            offset: null,
            contentType: mimeType,
            stream: responseStream,
          ));
        } else {
          request.complete(StreamAudioResponse(
            rangeRequestsSupported: originSupportsRangeRequests,
            sourceLength: start != null ? advertised : null,
            contentLength:
                effectiveEnd != null ? effectiveEnd - effectiveStart : null,
            offset: start,
            contentType: mimeType,
            stream: responseStream,
          ));
        }
      }
      final notReadyRequests = _requests
          .where((request) =>
              originSupportsRangeRequests &&
              request.start != null &&
              (request.start!) >= _progress)
          .toList();
      // Process any requests that start beyond the cache.
      // 注：此处如实宣告真实 sourceLength（不做截断）——截断宣告后 AVPlayer
      // 视资源为 N MB，只有拖动越过宣告边界时才可能产生这类请求，此时
      // 如实服务才是正确行为。
      for (var request in notReadyRequests) {
        _requests.remove(request);
        final start = request.start!;
        final end = request.end ?? sourceLength;
        final rangeClient = HttpClient()..connectionTimeout = connectTimeout;

        final rangeRequest = _HttpRangeRequest(start, end);
        _getUrl(rangeClient, uri, headers: {
          if (headers != null) ...headers,
          HttpHeaders.rangeHeader: rangeRequest.header,
        }).then((httpRequest) async {
          final rangeResponse =
              await httpRequest.close().timeout(responseHeaderTimeout);
          if (rangeResponse.statusCode != 206) {
            rangeClient.close(force: true);
            throw Exception('HTTP Status Error: ${rangeResponse.statusCode}');
          }
          request.complete(StreamAudioResponse(
            rangeRequestsSupported: originSupportsRangeRequests,
            sourceLength: sourceLength,
            contentLength: end != null ? end - start : null,
            offset: start,
            contentType: mimeType,
            stream: rangeResponse,
          ));
          // force=false：等 rangeResponse 读完后回收底层连接池，避免长时间播放泄漏 socket
          rangeClient.close();
        }, onError: (dynamic e, StackTrace? stackTrace) {
          rangeClient.close(force: true);
          request.fail(e, stackTrace);
        }).onError((Object e, StackTrace st) {
          rangeClient.close(force: true);
          request.fail(e, st);
        });
      }
    }

    subscription = _subscription = response.listen((data) async {
      // 逐块串行：处理期间暂停 HTTP 流，本块写盘并 flush 后才接收下一块
      //（含 onDone）。跟随读取的响应据此保证读到的都是已落盘数据，
      // 下载完成时 .part 也已完整。
      _stallTimer?.cancel();
      subscription.pause();
      try {
        if (failed || !_downloading) return;
        if (_progress == 0) {
          // 首个数据块：内容魔数最权威，总是覆盖响应头/URL 推断（CDN 可能
          // 把 fMP4 错标为 audio/mpeg，AVPlayer 会用 MP3 解析器扫全文件，
          // 拖到快下完才开播）；魔数无法识别时才回退到既有推断。
          final sniffed = sniffMimeFromBytes(data);
          if (sniffed != null) {
            mimeType = sniffed;
          } else if (mimeType.isEmpty) {
            mimeType = 'audio/mpeg';
          }
          _logger.info(
              '[$bvid:$cid] fetch: first chunk ${data.length}B (${sw.elapsed}), '
              'mime=$mimeType, pendingRequests=${_requests.length}');
        }
        probeMoovPosition(data);
        sink.add(data);
        await sink.flush();
        if (failed || !_downloading) return;
        _progress += data.length;
        tail.advance(_progress);
        _drainPendingRequests ??= drainPendingRequests;
        final newPercentProgress = (sourceLength == null)
            ? 0
            : (sourceLength == 0)
                ? 100
                // CDN 实发可能多于 Content-Length：钳制防进度超 100%
                : min(100, 100 * _progress ~/ sourceLength);
        updateProgress(newPercentProgress);
        drainPendingRequests();
      } finally {
        // 中途抛错必须恢复订阅，否则订阅永久 pause、下载停摆
        subscription.resume();
        if (_downloading && !failed) {
          resetStallTimer();
        }
      }
    }, onDone: () async {
      _stallTimer?.cancel();
      _stallTimer = null;
      _drainPendingRequests = null;
      if (failed || !_downloading) return;
      // 某些 CDN 会以正常 EOF 结束一个短于 Content-Length 的响应。
      // 这种 .part 绝不能提升为正式缓存，否则后续播放只会反复读取坏文件。
      if (sourceLength != null && _progress < sourceLength) {
        final error = StateError(
            'truncated download: $_progress bytes received, expected $sourceLength');
        _logger.severe('[$bvid:$cid] $error');
        await failDownload(error, StackTrace.current);
        return;
      }
      _logger.info('[$bvid:$cid] fetch: download complete (${sw.elapsed})');
      if (sourceLength == null) {
        updateProgress(100);
      }
      // Close the write handle before renaming: Windows refuses to rename a
      // file while the IOSink is still open (errno 32 / sharing violation).
      final sinkToClose = _sink;
      _sink = null;
      if (sinkToClose != null) {
        try {
          await sinkToClose.flush();
          await sinkToClose.close();
        } catch (e) {
          _logger.warning('[$bvid:$cid] close partial cache sink failed: $e');
        }
      }
      if (failed || !_downloading) {
        // cancelDownload() 可能在关流窗口内运行；若当时句柄未释放导致
        // Windows 删 .part 失败，且尚无新下载接管该路径，这里顺手补删。
        if (!_inflightDownloads.containsKey(_downloadKey)) {
          try {
            final part = await _partialCacheFile;
            if (part.existsSync()) await part.delete();
          } catch (_) {}
        }
        return;
      }
      // 防御式改名：.part 可能已被并发清理（取消/其他实例）。主文件已
      // 存在视为成功（同路径在途下载已完成并改名）；两者都不存在则
      // 下载产物丢失，按失败收尾（不落库、以错误完成 completer）。
      try {
        final part = await _partialCacheFile;
        if (part.existsSync()) {
          // Windows: a transient reader handle may still hold .part for a few
          // milliseconds; retry briefly before giving up.
          for (var attempt = 0;; attempt++) {
            if (failed || !_downloading) return;
            try {
              part.renameSync(localFile.path);
              break;
            } on FileSystemException {
              if (attempt >= 10 || !part.existsSync()) {
                rethrow;
              }
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
          }
        }
      } catch (e) {
        _logger.warning('[$bvid:$cid] rename partial cache failed: $e');
      }
      if (failed || !_downloading) return;
      if (!localFile.existsSync()) {
        _logger.severe('[$bvid:$cid] download artifact missing after done');
        tail.fail(StateError('download artifact missing'), StackTrace.current);
        _response = null; // 与失败路径一致：允许后续 request 重启下载
        _downloading = false;
        if (identical(_inflightDownloads[_downloadKey], downloadComplete)) {
          _inflightDownloads.remove(_downloadKey);
        }
        if (!_downloadCompleteCompleter.isCompleted) {
          _downloadCompleteCompleter
              .completeError(StateError('download artifact missing'));
        }
        await subscription.cancel();
        httpClient.close();
        return;
      }
      // 数据已全部落盘（逐块 flush）且已改名：跟随读取者读完即结束
      tail.finish();
      // 最后一块之后、改名之前到达的请求：不会再有数据块触发处理，
      // 直接按正式缓存文件响应（否则挂起直到播放器超时报错）
      if (_requests.isNotEmpty) {
        final length = localFile.lengthSync();
        for (final request in _requests.toList()) {
          _requests.remove(request);
          request.complete(StreamAudioResponse(
            rangeRequestsSupported: true,
            sourceLength: request.start != null ? length : null,
            contentLength: (request.end ?? length) - (request.start ?? 0),
            offset: request.start,
            contentType: mimeType,
            stream: localFile.openRead(request.start, request.end),
          ));
        }
      }
      // 最终确定的 mime（可能来自内容嗅探）在下载完成后写入
      await (await _mimeFile).writeAsString(mimeType);
      await subscription.cancel();
      httpClient.close();
      _downloading = false;

      // Save cache metadata first
      if (!debugSkipCacheMetadata) {
        await DatabaseManager.saveCacheMetadata(bvid, cid, localFile,
            qualityId: qualityId);
      }

      // 文件已改名、元数据已落库：此刻起换源监听者可安全使用主文件
      if (!_downloadCompleteCompleter.isCompleted) {
        _downloadCompleteCompleter.complete();
      }
      if (identical(_inflightDownloads[_downloadKey], downloadComplete)) {
        _inflightDownloads.remove(_downloadKey);
      }

      // Add a small delay before cleaning up cache to avoid database lock issues
      await Future.delayed(const Duration(milliseconds: 100));

      // Clean up cache as a separate operation
      if (!debugSkipCacheMetadata) {
        DatabaseManager.cleanupCache(ignoreFile: localFile);
      }
    }, onError: (Object e, StackTrace stackTrace) async {
      await failDownload(e, stackTrace);
    }, cancelOnError: true);
    resetStallTimer();
    return response;
  }

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    _logger.info('[$bvid:$cid] proxy request: start=$start end=$end');
    final file = await localFile;
    if (file.existsSync()) {
      final sourceLength = file.lengthSync();
      return StreamAudioResponse(
        rangeRequestsSupported: true,
        sourceLength: start != null ? sourceLength : null,
        contentLength: (end ?? sourceLength) - (start ?? 0),
        offset: start,
        contentType: await _readCachedMimeType(),
        stream: file.openRead(start, end).asBroadcastStream(),
      );
    }
    // 同 bvid:cid 的他方实例正在下载同一文件：等待其完成后改从文件
    // 服务（他方失败则落空到下方自己的下载流程）
    if (!_downloading) {
      final inflight = _inflightDownloads[_downloadKey];
      if (inflight != null && !identical(inflight, downloadComplete)) {
        _logger.info('[$bvid:$cid] request: waiting for in-flight download');
        try {
          await inflight;
        } catch (_) {}
        if (file.existsSync()) {
          _logger.info('[$bvid:$cid] request: serving from in-flight result');
          _downloadProgressSubject.add(1.0);
          if (!_downloadCompleteCompleter.isCompleted) {
            _downloadCompleteCompleter.complete();
          }
          final sourceLength = file.lengthSync();
          return StreamAudioResponse(
            rangeRequestsSupported: true,
            sourceLength: start != null ? sourceLength : null,
            contentLength: (end ?? sourceLength) - (start ?? 0),
            offset: start,
            contentType: await _readCachedMimeType(),
            stream: file.openRead(start, end).asBroadcastStream(),
          );
        }
      }
    }
    final byteRangeRequest = _StreamingByteRangeRequest(start, end);
    _requests.add(byteRangeRequest);
    if (_response == null) {
      // 占位注册与启动下载之间无 await，并发 request 在此原子交错：
      // 后到者在上方 inflight 检查处必然看到占位并转为等待
      _inflightDownloads[_downloadKey] ??= downloadComplete;
      _response =
          _fetch().catchError((dynamic error, StackTrace? stackTrace) async {
        // So that we can restart later
        _response = null;
        // Cancel any pending request
        for (final req in _requests) {
          req.fail(error, stackTrace);
        }
        // _fetch 在 listen 挂接前失败（playurl 解析失败、DNS/TLS、CDN
        // 5xx 等）时流内 onError 不会运行：必须在此补齐清理三件套，否则
        // _downloading 滞留 true、in-flight 占位永不完成，等待同曲
        // 下载的其他实例永久挂死且无任何错误上报
        _downloading = false;
        if (identical(_inflightDownloads[_downloadKey], downloadComplete)) {
          _inflightDownloads.remove(_downloadKey);
        }
        if (!_downloadCompleteCompleter.isCompleted) {
          _downloadCompleteCompleter.completeError(error, stackTrace);
        }
        return Future<HttpClientResponse>.error(error as Object, stackTrace);
      });
    } else if (_drainPendingRequests != null) {
      // 下载已拿到首块：立即可从 .part 跟随服务或走 range，不必苦等下一块 CDN 数据
      _drainPendingRequests!();
    }
    // 响应流均为单订阅：播放器断开（切歌/拖动）即取消，跟随读取随之
    // 停止。下载失败的复位（_response = null、失败挂起请求）由
    // failDownload 统一完成，不再挂旁路监听——旧实现为此把流转成广播流，
    // 断开后上游永不取消
    return byteRangeRequest.future;
  }
}

/// 一次下载的落盘进度与结局，供跟随读取的响应流等待新数据。每次
/// _fetch 新建一个：取消/重启后旧响应仍绑定旧实例，不会读到新下载的数据。
class _DownloadTail {
  int flushed = 0;
  bool finished = false;
  Object? error;
  StackTrace? errorStack;
  final _changes = StreamController<void>.broadcast();

  bool get settled => finished || error != null;

  /// 下一次进度/结局变化
  Future<void> get changed => _changes.stream.first;

  void advance(int bytes) {
    flushed = bytes;
    _changes.add(null);
  }

  void finish() {
    if (settled) return;
    finished = true;
    _changes.add(null);
  }

  void fail(Object e, StackTrace st) {
    if (settled) return;
    error = e;
    errorStack = st;
    _changes.add(null);
  }
}

/// 跟随下载进度从缓存文件读取 [start, end) 的响应流。只读已落盘的数据，
/// 内存占用与文件大小无关；消费方暂停（播放器缓冲已满）时停止读取，
/// 取消（切歌/拖动）时立即结束。每块读取都重新打开文件：下载完成时
/// .part 会改名为正式缓存（[fileOf] 随之返回新路径），也避免长期持有
/// 句柄妨碍改名（Windows）。
Stream<List<int>> _followDownload(
    _DownloadTail tail, File Function() fileOf, int start, int? end) {
  const chunkBytes = 256 * 1024;
  late final StreamController<List<int>> controller;
  final cancelled = Completer<void>();
  var position = start;
  var pumping = false;

  Future<List<int>> readChunk(int length) async {
    RandomAccessFile raf;
    try {
      raf = await fileOf().open();
    } on FileSystemException {
      // 恰逢 .part 改名的瞬间：按改名后的路径再试一次
      raf = await fileOf().open();
    }
    try {
      await raf.setPosition(position);
      return await raf.read(length);
    } finally {
      await raf.close();
    }
  }

  Future<void> pump() async {
    if (pumping) return;
    pumping = true;
    try {
      while (!cancelled.isCompleted && !controller.isPaused) {
        if (end != null && position >= end) {
          controller.close();
          return;
        }
        final available = end == null ? tail.flushed : min(end, tail.flushed);
        if (position < available) {
          final chunk = await readChunk(min(available - position, chunkBytes));
          if (cancelled.isCompleted) return;
          if (chunk.isEmpty) {
            throw StateError('cache file shorter than download progress');
          }
          position += chunk.length;
          controller.add(chunk);
          continue;
        }
        final error = tail.error;
        if (error != null) {
          controller.addError(error, tail.errorStack);
          controller.close();
          return;
        }
        if (tail.finished) {
          controller.close();
          return;
        }
        await Future.any([tail.changed, cancelled.future]);
      }
    } catch (e, st) {
      if (!cancelled.isCompleted && !controller.isClosed) {
        controller.addError(e, st);
        controller.close();
      }
    } finally {
      pumping = false;
    }
  }

  controller = StreamController<List<int>>(
    onListen: pump,
    onResume: pump,
    onCancel: () {
      if (!cancelled.isCompleted) cancelled.complete();
    },
  );
  return controller.stream;
}

/// Request parameters for a [StreamAudioSource].
class _StreamingByteRangeRequest {
  /// The start of the range request.
  final int? start;

  /// The end of the range request.
  final int? end;

  /// Completes when the response is available.
  final _completer = Completer<StreamAudioResponse>();

  _StreamingByteRangeRequest(this.start, this.end);

  /// The response for this request.
  Future<StreamAudioResponse> get future => _completer.future;

  /// Completes this request with the given [response].
  void complete(StreamAudioResponse response) {
    if (_completer.isCompleted) {
      return;
    }
    _completer.complete(response);
  }

  /// Fails this request with the given [error] and [stackTrace].
  void fail(dynamic error, [StackTrace? stackTrace]) {
    if (_completer.isCompleted) {
      return;
    }
    _completer.completeError(error as Object, stackTrace);
  }
}

Future<HttpClientRequest> _getUrl(HttpClient client, Uri uri,
    {Map<String, String>? headers}) async {
  final request = await client.getUrl(uri);
  if (headers != null) {
    final host = request.headers.value(HttpHeaders.hostHeader);
    request.headers.clear();
    request.headers.set(HttpHeaders.contentLengthHeader, '0');
    headers.forEach((name, value) => request.headers.set(name, value));
    if (host != null) {
      request.headers.set(HttpHeaders.hostHeader, host);
    }
    if (client.userAgent != null) {
      request.headers.set(HttpHeaders.userAgentHeader, client.userAgent!);
    }
  }
  // Match ExoPlayer's native behavior
  request.maxRedirects = 20;
  return request;
}

/// Encapsulates the start and end of an HTTP range request.
class _HttpRangeRequest {
  /// The starting byte position of the range request.
  final int start;

  /// The last byte position of the range request, or `null` if requesting
  /// until the end of the media.
  final int? end;

  /// The end byte position (exclusive), defaulting to `null`.
  int? get endEx => end == null ? null : end! + 1;

  _HttpRangeRequest(this.start, this.end);

  /// Format a range header for this request.
  String get header =>
      'bytes=$start-${end != null ? (end! - 1).toString() : ""}';
}
