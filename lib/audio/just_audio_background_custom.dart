// from https://github.com/ryanheise/just_audio/commit/144b7aff0594d8606b7cbd271212036072a0fd9c
// diff:
/*
    final controls = [
      if (hasPrevious) MediaControl.skipToPrevious,
      if (_playing) MediaControl.pause else MediaControl.play,
      // MediaControl.stop,  <------
      if (hasNext) MediaControl.skipToNext,
    ];
*/

/*
  int? getRelativeIndex(int offset) {
    if (currentQueue.isEmpty || index == null) return null;
    // if (_repeatMode == AudioServiceRepeatMode.one) return index;
    ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
    if (effectiveIndices.isEmpty) return null;
    if (index! >= effectiveIndicesInv.length) return null;
    final invPos = effectiveIndicesInv[index!];
    var newInvPos = invPos + offset;
    if (newInvPos >= effectiveIndices.length || newInvPos < 0) {
      if (_repeatMode == AudioServiceRepeatMode.all) {
        newInvPos %= effectiveIndices.length;
      } else {
        return null;
      }
    }
    final result = effectiveIndices[newInvPos];
    return result;
  }
*/

import 'dart:async';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:bmsc/util/art_cache.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:rxdart/rxdart.dart';
import 'package:synchronized/synchronized.dart';

export 'package:audio_service/audio_service.dart' show MediaItem;

late SwitchAudioHandler _audioHandler;
late JustAudioPlatform _platform;

/// Provides the [init] method to initialise just_audio for background playback.
class JustAudioBackground {
  /// Initialise just_audio for background playback. This should be called from
  /// your app's `main` method. e.g.:
  ///
  /// ```dart
  /// Future<void> main() async {
  ///   await JustAudioBackground.init(
  ///     androidNotificationChannelId: 'com.ryanheise.bg_demo.channel.audio',
  ///     androidNotificationChannelName: 'Audio playback',
  ///     androidNotificationOngoing: true,
  ///   );
  ///   runApp(MyApp());
  /// }
  /// ```
  ///
  /// Each parameter controls a behaviour in audio_service. Consult
  /// audio_service's `AudioServiceConfig` API documentation for more
  /// information.
  static Future<void> init({
    bool androidResumeOnClick = true,
    String? androidNotificationChannelId,
    String androidNotificationChannelName = 'Notifications',
    String? androidNotificationChannelDescription,
    Color? notificationColor,
    String androidNotificationIcon = 'mipmap/ic_launcher',
    bool androidShowNotificationBadge = false,
    bool androidNotificationClickStartsActivity = true,
    bool androidNotificationOngoing = false,
    bool androidStopForegroundOnPause = true,
    int? artDownscaleWidth,
    int? artDownscaleHeight,
    Duration fastForwardInterval = const Duration(seconds: 10),
    Duration rewindInterval = const Duration(seconds: 10),
    bool preloadArtwork = false,
    Map<String, dynamic>? androidBrowsableRootExtras,
  }) async {
    WidgetsFlutterBinding.ensureInitialized();
    await _JustAudioBackgroundPlugin.setup(
      androidResumeOnClick: androidResumeOnClick,
      androidNotificationChannelId: androidNotificationChannelId,
      androidNotificationChannelName: androidNotificationChannelName,
      androidNotificationChannelDescription:
          androidNotificationChannelDescription,
      notificationColor: notificationColor,
      androidNotificationIcon: androidNotificationIcon,
      androidShowNotificationBadge: androidShowNotificationBadge,
      androidNotificationClickStartsActivity:
          androidNotificationClickStartsActivity,
      androidNotificationOngoing: androidNotificationOngoing,
      androidStopForegroundOnPause: androidStopForegroundOnPause,
      artDownscaleWidth: artDownscaleWidth,
      artDownscaleHeight: artDownscaleHeight,
      fastForwardInterval: fastForwardInterval,
      rewindInterval: rewindInterval,
      preloadArtwork: preloadArtwork,
      androidBrowsableRootExtras: androidBrowsableRootExtras,
    );
  }
}

class _JustAudioBackgroundPlugin extends JustAudioPlatform {
  static Future<void> setup({
    bool androidResumeOnClick = true,
    String? androidNotificationChannelId,
    String androidNotificationChannelName = 'Notifications',
    String? androidNotificationChannelDescription,
    Color? notificationColor,
    String androidNotificationIcon = 'mipmap/ic_launcher',
    bool androidShowNotificationBadge = false,
    bool androidNotificationClickStartsActivity = true,
    bool androidNotificationOngoing = false,
    bool androidStopForegroundOnPause = true,
    int? artDownscaleWidth,
    int? artDownscaleHeight,
    Duration fastForwardInterval = const Duration(seconds: 10),
    Duration rewindInterval = const Duration(seconds: 10),
    bool preloadArtwork = false,
    Map<String, dynamic>? androidBrowsableRootExtras,
  }) async {
    _platform = JustAudioPlatform.instance;
    JustAudioPlatform.instance = _JustAudioBackgroundPlugin();
    _audioHandler = await AudioService.init(
      builder: () => SwitchAudioHandler(BaseAudioHandler()),
      config: AudioServiceConfig(
        androidResumeOnClick: androidResumeOnClick,
        androidNotificationChannelId: androidNotificationChannelId,
        androidNotificationChannelName: androidNotificationChannelName,
        androidNotificationChannelDescription:
            androidNotificationChannelDescription,
        notificationColor: notificationColor,
        androidNotificationIcon: androidNotificationIcon,
        androidShowNotificationBadge: androidShowNotificationBadge,
        androidNotificationClickStartsActivity:
            androidNotificationClickStartsActivity,
        androidNotificationOngoing: androidNotificationOngoing,
        androidStopForegroundOnPause: androidStopForegroundOnPause,
        artDownscaleWidth: artDownscaleWidth,
        artDownscaleHeight: artDownscaleHeight,
        fastForwardInterval: fastForwardInterval,
        rewindInterval: rewindInterval,
        preloadArtwork: preloadArtwork,
        androidBrowsableRootExtras: androidBrowsableRootExtras,
      ),
    );
  }

  _JustAudioPlayer? _player;
  String? _playerId;

  _JustAudioBackgroundPlugin();

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    if (_playerId != null) {
      throw PlatformException(
        code: "error",
        message: "just_audio_background supports only a single player instance",
      );
    }
    _playerId = request.id;
    _player ??= _JustAudioPlayer(initRequest: request);
    return _player!;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(
      DisposePlayerRequest request) async {
    if (request.id == _playerId) {
      _playerId = null;
      final player = _player;
      _player = null;
      await player?.release();
    }
    return DisposePlayerResponse();
  }

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
      DisposeAllPlayersRequest request) async {
    _playerId = null;
    final player = _player;
    _player = null;
    await player?.release();
    return DisposeAllPlayersResponse();
  }
}

final _PlayerAudioHandler _playerAudioHandler = _PlayerAudioHandler();

class _JustAudioPlayer extends AudioPlayerPlatform {
  final InitRequest initRequest;
  final eventController =
      StreamController<PlaybackEventMessage>.broadcast(sync: true);
  final playerDataController =
      StreamController<PlayerDataMessage>.broadcast(sync: true);
  late final StreamSubscription<PlaybackEventMessage> _playbackEventSub;
  late final StreamSubscription<bool> _playingEventSub;

  _JustAudioPlayer({required this.initRequest}) : super(initRequest.id) {
    eventController.onCancel = _playerAudioHandler.cancelStreamSubscriptions;
    _playerAudioHandler._initPlayer(initRequest);
    _audioHandler.inner = _playerAudioHandler;
    _playbackEventSub = _audioHandler.customEvent
        .whereType<PlaybackEventMessage>()
        .listen(eventController.add);
    _playingEventSub = _audioHandler.customEvent
        .whereType<_PlayingEvent>()
        .map((event) => event.playing)
        .distinct()
        .listen((playing) {
      playerDataController.add(PlayerDataMessage(playing: playing));
    });
  }

  PlaybackState get playbackState => _audioHandler.playbackState.nvalue!;

  Future<void> release() async {
    await _playbackEventSub.cancel();
    await _playingEventSub.cancel();
    await _audioHandler.stop();
  }

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream =>
      eventController.stream;

  @override
  Stream<PlayerDataMessage> get playerDataMessageStream =>
      playerDataController.stream;

  @override
  Future<LoadResponse> load(LoadRequest request) =>
      _playerAudioHandler.customLoad(request);

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    await _audioHandler.play();
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    await _audioHandler.pause();
    return PauseResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) =>
      _playerAudioHandler.customSetVolume(request);

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async {
    await _playerAudioHandler.setSpeed(request.speed);
    return SetSpeedResponse();
  }

  @override
  Future<SetPitchResponse> setPitch(SetPitchRequest request) async {
    await _playerAudioHandler.customSetPitch(request);
    return SetPitchResponse();
  }

  @override
  Future<SetSkipSilenceResponse> setSkipSilence(
      SetSkipSilenceRequest request) async {
    await _playerAudioHandler.customSetSkipSilence(request);
    return SetSkipSilenceResponse();
  }

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async {
    await _audioHandler
        .setRepeatMode(AudioServiceRepeatMode.values[request.loopMode.index]);
    return SetLoopModeResponse();
  }

  @override
  Future<SetShuffleModeResponse> setShuffleMode(
      SetShuffleModeRequest request) async {
    await _audioHandler.setShuffleMode(
        AudioServiceShuffleMode.values[request.shuffleMode.index]);
    return SetShuffleModeResponse();
  }

  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(
          SetShuffleOrderRequest request) =>
      _playerAudioHandler.customSetShuffleOrder(request);

  @override
  Future<SetWebCrossOriginResponse> setWebCrossOrigin(
      SetWebCrossOriginRequest request) async {
    await _playerAudioHandler.customSetWebCrossOrigin(request);
    return SetWebCrossOriginResponse();
  }

  @override
  Future<SetWebSinkIdResponse> setWebSinkId(SetWebSinkIdRequest request) async {
    // 此前误用 throw 代替 return（响应对象被当异常抛）且未 await
    await _playerAudioHandler.customSetWebSinkId(request);
    return SetWebSinkIdResponse();
  }

  @override
  Future<SeekResponse> seek(SeekRequest request) =>
      _playerAudioHandler.customPlayerSeek(request);

  @override
  Future<ConcatenatingInsertAllResponse> concatenatingInsertAll(
          ConcatenatingInsertAllRequest request) =>
      _playerAudioHandler.customConcatenatingInsertAll(request);

  @override
  Future<ConcatenatingRemoveRangeResponse> concatenatingRemoveRange(
          ConcatenatingRemoveRangeRequest request) =>
      _playerAudioHandler.customConcatenatingRemoveRange(request);

  @override
  Future<ConcatenatingMoveResponse> concatenatingMove(
          ConcatenatingMoveRequest request) =>
      _playerAudioHandler.customConcatenatingMove(request);

  @override
  Future<SetAndroidAudioAttributesResponse> setAndroidAudioAttributes(
          SetAndroidAudioAttributesRequest request) =>
      _playerAudioHandler.customSetAndroidAudioAttributes(request);

  @override
  Future<SetAutomaticallyWaitsToMinimizeStallingResponse>
      setAutomaticallyWaitsToMinimizeStalling(
              SetAutomaticallyWaitsToMinimizeStallingRequest request) =>
          _playerAudioHandler
              .customSetAutomaticallyWaitsToMinimizeStalling(request);

  @override
  Future<AndroidEqualizerBandSetGainResponse> androidEqualizerBandSetGain(
          AndroidEqualizerBandSetGainRequest request) =>
      _playerAudioHandler.customAndroidEqualizerBandSetGain(request);

  @override
  Future<AndroidEqualizerGetParametersResponse> androidEqualizerGetParameters(
          AndroidEqualizerGetParametersRequest request) =>
      _playerAudioHandler.customAndroidEqualizerGetParameters(request);

  @override
  Future<AndroidLoudnessEnhancerSetTargetGainResponse>
      androidLoudnessEnhancerSetTargetGain(
              AndroidLoudnessEnhancerSetTargetGainRequest request) =>
          _playerAudioHandler
              .customAndroidLoudnessEnhancerSetTargetGain(request);

  @override
  Future<AudioEffectSetEnabledResponse> audioEffectSetEnabled(
          AudioEffectSetEnabledRequest request) =>
      _playerAudioHandler.customAudioEffectSetEnabled(request);

  @override
  Future<SetAllowsExternalPlaybackResponse> setAllowsExternalPlayback(
          SetAllowsExternalPlaybackRequest request) =>
      _playerAudioHandler.customSetAllowsExternalPlayback(request);

  @override
  Future<SetCanUseNetworkResourcesForLiveStreamingWhilePausedResponse>
      setCanUseNetworkResourcesForLiveStreamingWhilePaused(
              SetCanUseNetworkResourcesForLiveStreamingWhilePausedRequest
                  request) =>
          _playerAudioHandler
              .customSetCanUseNetworkResourcesForLiveStreamingWhilePaused(
                  request);

  @override
  Future<SetPreferredPeakBitRateResponse> setPreferredPeakBitRate(
          SetPreferredPeakBitRateRequest request) =>
      _playerAudioHandler.customSetPreferredPeakBitRate(request);
}

class _PlayerAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler {
  final _lock = Lock();
  var _playerCompleter = _ValueCompleter<AudioPlayerPlatform>();
  InitRequest? _lastInitRequest;
  bool _initializing = false;
  Completer<void> _playerDisposed = Completer<void>();
  static const Duration _playerRpcTimeout = Duration(seconds: 8);
  PlaybackEventMessage _justAudioEvent = PlaybackEventMessage(
    processingState: ProcessingStateMessage.idle,
    updateTime: DateTime.now(),
    updatePosition: Duration.zero,
    bufferedPosition: Duration.zero,
    duration: null,
    icyMetadata: null,
    currentIndex: null,
    androidAudioSessionId: null,
  );
  AudioSourceMessage? _source;
  bool _playing = false;
  double _speed = 1.0;
  _Seeker? _seeker;
  AudioServiceRepeatMode _repeatMode = AudioServiceRepeatMode.none;
  AudioServiceShuffleMode _shuffleMode = AudioServiceShuffleMode.none;
  List<int> _shuffleIndices = [];
  List<int> _shuffleIndicesInv = [];
  List<int> _effectiveIndices = [];
  List<int> _effectiveIndicesInv = [];

  Future<AudioPlayerPlatform> get _player => _playerCompleter.future;
  int? index;
  MediaItem? get currentMediaItem =>
      index != null && index! >= 0 && index! < currentQueue.length
          ? currentQueue[index!]
          : null;

  List<MediaItem> get currentQueue => queue.value;
  StreamSubscription<TrackInfo>? _trackInfoSubscription;

  /// 广播 mediaItem，并在后台补齐 iOS 锁屏封面：audio_service 的 iOS 端
  /// 不从 artUri 加载封面，只认 extras['artCacheFile'] 本地文件；下载完成
  /// 且仍是当前曲目时更新队列副本并重新广播。
  void _emitMediaItem(MediaItem item) {
    mediaItem.add(item);
    if (item.artUri == null) return;
    if (item.extras?['artCacheFile'] != null) return;
    resolveArtCacheFile(item.artUri).then((uri) {
      if (uri == null) return;
      // 必须是同一实例而非仅同 id：换源（swap）后队列同位置是同 id 的
      // 新 MediaItem，旧 item 的回调若覆盖会短暂丢失新 extras
      //（cached/qualityId）；新 item 自身的回调会负责它的封面。
      if (!identical(currentMediaItem, item)) return;
      final updated = item.copyWith(extras: {
        ...?item.extras,
        'artCacheFile': uri.toFilePath(),
      });
      final i = index;
      if (i != null && i >= 0 && i < currentQueue.length) {
        currentQueue[i] = updated;
      }
      mediaItem.add(updated);
    }).catchError((_) {});
  }

  Future<void> _initPlayer(InitRequest initRequest) =>
      _lock.synchronized(() async {
        _lastInitRequest = initRequest;
        final previous = _playerCompleter.value;
        if (previous != null) {
          if (!_playerDisposed.isCompleted) _playerDisposed.complete();
          await cancelStreamSubscriptions();
          _playerCompleter = _ValueCompleter<AudioPlayerPlatform>();
          await _platform.disposePlayer(DisposePlayerRequest(id: previous.id));
        }
        _playerDisposed = Completer<void>();
        _initializing = true;
        try {
          final player = await _platform.init(initRequest);
          _playerCompleter.complete(player);
          final playbackEventMessageStream = player.playbackEventMessageStream;
          _trackInfoSubscription = playbackEventMessageStream
              .map((event) {
                index = event.currentIndex ?? _justAudioEvent.currentIndex;
                _justAudioEvent = event;
                customEvent.add(event);
                _broadcastState();
                return event;
              })
              .map((event) => TrackInfo(event.currentIndex, event.duration))
              .distinct()
              .debounceTime(const Duration(milliseconds: 100))
              .map((track) {
                // Platform may send us a null duration on dispose, which we should
                // ignore.
                final currentMediaItem = this.currentMediaItem;
                if (currentMediaItem != null) {
                  if (track.duration == null &&
                      currentMediaItem.duration != null) {
                    return TrackInfo(track.index, currentMediaItem.duration);
                  }
                }
                return track;
              })
              .distinct()
              .listen((track) {
                if (currentMediaItem != null && index != null) {
                  if (track.duration != currentMediaItem!.duration &&
                      (index! < queue.nvalue!.length &&
                          track.duration != null)) {
                    currentQueue[index!] = currentQueue[index!]
                        .copyWith(duration: track.duration);
                    queue.add(currentQueue);
                  }
                  _emitMediaItem(currentMediaItem!);
                }
              }, onError: (Object e, [StackTrace? st]) {});
        } finally {
          _initializing = false;
        }
      });

  Future<AudioPlayerPlatform?> _acquirePlayer(
      {bool allowReinit = false}) async {
    final existing = _playerCompleter.value;
    if (existing != null) return existing;
    if (_initializing) {
      try {
        return await _playerCompleter.future.timeout(_playerRpcTimeout);
      } catch (_) {
        return _playerCompleter.value;
      }
    }
    if (allowReinit && _lastInitRequest != null) {
      await _initPlayer(_lastInitRequest!);
      return _playerCompleter.value;
    }
    return null;
  }

  /// 安全调用底层播放器：避免外部 stop() 置空 _playerCompleter 后永久挂死，
  /// 或 ExoPlayer release() 丢弃队列变更回调导致 ConcatenatingAudioSource._lock
  /// 永久死锁（#33）。
  Future<T> _callPlayer<T>(
    Future<T> Function(AudioPlayerPlatform player) call,
    T fallback, {
    Duration? timeout = _playerRpcTimeout,
    bool allowReinit = false,
  }) async {
    final player = await _acquirePlayer(allowReinit: allowReinit);
    if (player == null) return fallback;
    final disposed = _playerDisposed;
    final op = Future<T>.sync(() => call(player));
    op.ignore();
    try {
      final raced = Future.any<T>([
        op,
        disposed.future.then((_) => fallback),
      ]);
      if (timeout != null) {
        return await raced.timeout(timeout, onTimeout: () => fallback);
      }
      return await raced;
    } catch (_) {
      if (disposed.isCompleted) return fallback;
      rethrow;
    }
  }

  Future<void> cancelStreamSubscriptions() async {
    final trackInfoSubscription = _trackInfoSubscription;
    if (trackInfoSubscription != null) {
      _trackInfoSubscription = null;
      await trackInfoSubscription.cancel();
    }
  }

  @override
  Future<void> updateQueue(List<MediaItem> queue) async {
    this.queue.add(queue);
    if (mediaItem.nvalue == null &&
        index != null &&
        index! >= 0 &&
        index! < queue.length) {
      _emitMediaItem(queue[index!]);
    }
  }

  Future<LoadResponse> customLoad(LoadRequest request) async {
    _source = request.audioSourceMessage;
    _updateShuffleIndices();
    _updateQueue();
    final response = await _callPlayer(
      (player) => player.load(LoadRequest(
        audioSourceMessage: _source!,
        initialPosition: request.initialPosition,
        initialIndex: request.initialIndex,
      )),
      LoadResponse(duration: null),
      timeout: null,
      allowReinit: true,
    );
    return LoadResponse(duration: response.duration);
  }

  Future<SetVolumeResponse> customSetVolume(SetVolumeRequest request) =>
      _callPlayer((p) => p.setVolume(request), SetVolumeResponse());

  Future<SetSpeedResponse> customSetSpeed(SetSpeedRequest request) =>
      _callPlayer((p) => p.setSpeed(request), SetSpeedResponse());

  Future<SetPitchResponse> customSetPitch(SetPitchRequest request) =>
      _callPlayer((p) => p.setPitch(request), SetPitchResponse());

  Future<SetSkipSilenceResponse> customSetSkipSilence(
          SetSkipSilenceRequest request) =>
      _callPlayer((p) => p.setSkipSilence(request), SetSkipSilenceResponse());

  Future<SeekResponse> customPlayerSeek(SeekRequest request) =>
      _callPlayer((p) => p.seek(request), SeekResponse());

  Future<SetShuffleOrderResponse> customSetShuffleOrder(
      SetShuffleOrderRequest request) async {
    _source = request.audioSourceMessage;
    _updateShuffleIndices();
    _broadcastStateIfActive();
    return _callPlayer(
      (p) => p.setShuffleOrder(SetShuffleOrderRequest(
        audioSourceMessage: _source!,
      )),
      SetShuffleOrderResponse(),
    );
  }

  Future<SetWebCrossOriginResponse> customSetWebCrossOrigin(
          SetWebCrossOriginRequest request) =>
      _callPlayer(
          (p) => p.setWebCrossOrigin(request), SetWebCrossOriginResponse());

  Future<SetWebSinkIdResponse> customSetWebSinkId(
          SetWebSinkIdRequest request) =>
      _callPlayer((p) => p.setWebSinkId(request), SetWebSinkIdResponse());

  Future<ConcatenatingInsertAllResponse> customConcatenatingInsertAll(
      ConcatenatingInsertAllRequest request) async {
    final cat = _source?.findCat(request.id);
    if (cat != null) {
      cat.children.insertAll(request.index, request.children);
      cat.shuffleOrder
          .replaceRange(0, cat.shuffleOrder.length, request.shuffleOrder);
      _updateShuffleIndices();
      _broadcastStateIfActive();
      _updateQueue();
    }
    return _callPlayer(
      (p) => p.concatenatingInsertAll(request),
      ConcatenatingInsertAllResponse(),
    );
  }

  Future<ConcatenatingRemoveRangeResponse> customConcatenatingRemoveRange(
      ConcatenatingRemoveRangeRequest request) async {
    final cat = _source?.findCat(request.id);
    if (cat != null) {
      cat.children.removeRange(request.startIndex, request.endIndex);
      cat.shuffleOrder
          .replaceRange(0, cat.shuffleOrder.length, request.shuffleOrder);
      _updateShuffleIndices();
      _broadcastStateIfActive();
      _updateQueue();
    }
    return _callPlayer(
      (p) => p.concatenatingRemoveRange(request),
      ConcatenatingRemoveRangeResponse(),
    );
  }

  Future<ConcatenatingMoveResponse> customConcatenatingMove(
      ConcatenatingMoveRequest request) async {
    final cat = _source?.findCat(request.id);
    if (cat != null) {
      cat.children
          .insert(request.newIndex, cat.children.removeAt(request.currentIndex));
      cat.shuffleOrder
          .replaceRange(0, cat.shuffleOrder.length, request.shuffleOrder);
      _updateShuffleIndices();
      _broadcastStateIfActive();
      _updateQueue();
    }
    return _callPlayer(
      (p) => p.concatenatingMove(request),
      ConcatenatingMoveResponse(),
    );
  }

  Future<SetAndroidAudioAttributesResponse> customSetAndroidAudioAttributes(
          SetAndroidAudioAttributesRequest request) =>
      _callPlayer(
        (p) => p.setAndroidAudioAttributes(request),
        SetAndroidAudioAttributesResponse(),
      );

  Future<SetAutomaticallyWaitsToMinimizeStallingResponse>
      customSetAutomaticallyWaitsToMinimizeStalling(
              SetAutomaticallyWaitsToMinimizeStallingRequest request) =>
          _callPlayer(
            (p) => p.setAutomaticallyWaitsToMinimizeStalling(request),
            SetAutomaticallyWaitsToMinimizeStallingResponse(),
          );

  Future<AndroidEqualizerBandSetGainResponse> customAndroidEqualizerBandSetGain(
          AndroidEqualizerBandSetGainRequest request) =>
      _callPlayer(
        (p) => p.androidEqualizerBandSetGain(request),
        AndroidEqualizerBandSetGainResponse(),
      );

  Future<AndroidEqualizerGetParametersResponse>
      customAndroidEqualizerGetParameters(
              AndroidEqualizerGetParametersRequest request) async =>
          await (await _player).androidEqualizerGetParameters(request);

  Future<AndroidLoudnessEnhancerSetTargetGainResponse>
      customAndroidLoudnessEnhancerSetTargetGain(
              AndroidLoudnessEnhancerSetTargetGainRequest request) =>
          _callPlayer(
            (p) => p.androidLoudnessEnhancerSetTargetGain(request),
            AndroidLoudnessEnhancerSetTargetGainResponse(),
          );

  Future<AudioEffectSetEnabledResponse> customAudioEffectSetEnabled(
          AudioEffectSetEnabledRequest request) =>
      _callPlayer(
        (p) => p.audioEffectSetEnabled(request),
        AudioEffectSetEnabledResponse(),
      );

  Future<SetAllowsExternalPlaybackResponse> customSetAllowsExternalPlayback(
          SetAllowsExternalPlaybackRequest request) =>
      _callPlayer(
        (p) => p.setAllowsExternalPlayback(request),
        SetAllowsExternalPlaybackResponse(),
      );

  Future<SetCanUseNetworkResourcesForLiveStreamingWhilePausedResponse>
      customSetCanUseNetworkResourcesForLiveStreamingWhilePaused(
              SetCanUseNetworkResourcesForLiveStreamingWhilePausedRequest
                  request) =>
          _callPlayer(
            (p) =>
                p.setCanUseNetworkResourcesForLiveStreamingWhilePaused(request),
            SetCanUseNetworkResourcesForLiveStreamingWhilePausedResponse(),
          );

  Future<SetPreferredPeakBitRateResponse> customSetPreferredPeakBitRate(
          SetPreferredPeakBitRateRequest request) =>
      _callPlayer(
        (p) => p.setPreferredPeakBitRate(request),
        SetPreferredPeakBitRateResponse(),
      );

  void _updateQueue() {
    assert(sequence.every((source) => source.tag is MediaItem),
        'Error : When using just_audio_background, you should always set a MediaItem tag on every AudioSource. See AudioSource.uri documentation for more information.');
    queue.add(sequence.map((source) => source.tag as MediaItem).toList());
  }

  void _updateShuffleIndices() {
    _shuffleIndices = _source?.shuffleIndices ?? [];
    // playlist 动态修改期间 shuffleOrder 可能比 sequence 长，截断保证
    // _effectiveIndicesInv 等下游计算不越界。
    if (_shuffleIndices.length > sequence.length) {
      _shuffleIndices = _shuffleIndices.sublist(0, sequence.length);
    }
    _effectiveIndices = _shuffleMode != AudioServiceShuffleMode.none
        ? _shuffleIndices
        : List.generate(sequence.length, (i) => i);
    _shuffleIndicesInv = List.filled(_effectiveIndices.length, 0);
    for (var i = 0; i < _effectiveIndices.length; i++) {
      _shuffleIndicesInv[_effectiveIndices[i]] = i;
    }
    _effectiveIndicesInv = _shuffleMode != AudioServiceShuffleMode.none
        ? _shuffleIndicesInv
        : List.generate(sequence.length, (i) => i);
  }

  List<IndexedAudioSourceMessage> get sequence => _source?.sequence ?? [];
  List<int> get shuffleIndices => _shuffleIndices;
  List<int> get effectiveIndices => _effectiveIndices;
  List<int> get shuffleIndicesInv => _shuffleIndicesInv;
  List<int> get effectiveIndicesInv => _effectiveIndicesInv;
  int? get nextIndex => getRelativeIndex(1);
  int? get previousIndex => getRelativeIndex(-1);
  bool get hasNext => nextIndex != null;
  bool get hasPrevious => previousIndex != null;

  int? getRelativeIndex(int offset) {
    if (currentQueue.isEmpty || index == null) return null;
    // 与 UI 的 seekToNext/PreviousRegardlessOfLoopMode 语义保持一致：
    // 单曲循环时也能切到上一首/下一首，而不是停在当前曲
    if (effectiveIndices.isEmpty) return null;
    if (index! >= effectiveIndicesInv.length) return null;
    final invPos = effectiveIndicesInv[index!];
    var newInvPos = invPos + offset;
    if (newInvPos >= effectiveIndices.length || newInvPos < 0) {
      if (_repeatMode == AudioServiceRepeatMode.all) {
        newInvPos %= effectiveIndices.length;
      } else {
        return null;
      }
    }
    final result = effectiveIndices[newInvPos];
    return result;
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    await _callPlayer(
      (p) => p.seek(SeekRequest(position: Duration.zero, index: index)),
      SeekResponse(),
    );
  }

  @override
  Future<void> skipToNext() async {
    if (hasNext) {
      await skipToQueueItem(nextIndex!);
    }
  }

  @override
  Future<void> skipToPrevious() async {
    if (hasPrevious) {
      await skipToQueueItem(previousIndex!);
    }
  }

  @override
  Future<void> play() async {
    if (_justAudioEvent.processingState == ProcessingStateMessage.completed) {
      await skipToQueueItem(0);
    }
    if (!_playing) {
      // 通知栏/锁屏/耳机/蓝牙按键的播放直接走到这里，绕过 just_audio
      // AudioPlayer.play() 里的 session.setActive(true)：冷启动后从通知栏
      // 首次播放、或焦点被其他应用永久夺走（audio_session 会随之放弃焦点）
      // 后再从通知栏恢复，都会在不持有音频焦点的情况下出声——与其他
      // 应用同时播放、来电不暂停、拔耳机不暂停（noisy 广播接收器只在
      // 申请到焦点时注册）。已持有焦点时 setActive 立即返回 true
      if (!await (await AudioSession.instance).setActive(true)) return;
      if (_playing) return;
      final needsReload = _playerCompleter.value == null && !_initializing;
      final player = await _acquirePlayer(allowReinit: true);
      if (player == null) return;
      if (needsReload && _source != null) {
        await _callPlayer(
          (p) => p.load(LoadRequest(
            audioSourceMessage: _source!,
            initialPosition: currentPosition,
            initialIndex: index,
          )),
          LoadResponse(duration: null),
        );
      }
      if (_playing) return;
      _updatePosition();
      customEvent.add(_PlayingEvent(_playing = true));
      _broadcastState();
      // play() 在暂停/停止/播完前不会完成，不能设短超时，但要在 dispose 时解除挂起
      await _callPlayer(
        (p) => p.play(PlayRequest()),
        PlayResponse(),
        timeout: null,
      );
    }
  }

  @override
  Future<void> pause() async {
    _updatePosition();
    customEvent.add(_PlayingEvent(_playing = false));
    _broadcastState();
    await _callPlayer((p) => p.pause(PauseRequest()), PauseResponse());
  }

  void _updatePosition() {
    _justAudioEvent = _justAudioEvent.copyWith(
      updatePosition: currentPosition,
      updateTime: DateTime.now(),
    );
  }

  @override
  Future<void> seek(Duration position) async {
    await _callPlayer(
      (p) => p.seek(SeekRequest(position: position)),
      SeekResponse(),
    );
  }

  @override
  Future<void> setSpeed(double speed) async {
    _speed = speed;
    await _callPlayer(
      (p) => p.setSpeed(SetSpeedRequest(speed: speed)),
      SetSpeedResponse(),
    );
  }

  @override
  Future<void> fastForward() =>
      _seekRelative(AudioService.config.fastForwardInterval);

  @override
  Future<void> rewind() => _seekRelative(-AudioService.config.rewindInterval);

  @override
  Future<void> seekForward(bool begin) async => _seekContinuously(begin, 1);

  @override
  Future<void> seekBackward(bool begin) async => _seekContinuously(begin, -1);

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    _repeatMode = repeatMode;
    _broadcastStateIfActive();
    await _callPlayer<SetLoopModeResponse>(
      (p) => p.setLoopMode(SetLoopModeRequest(
          loopMode: LoopModeMessage.values[
              min(LoopModeMessage.values.length - 1, repeatMode.index)])),
      SetLoopModeResponse(),
    );
  }

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    _shuffleMode = shuffleMode;
    _updateShuffleIndices();
    _broadcastStateIfActive();
    await _callPlayer<SetShuffleModeResponse>(
      (p) => p.setShuffleMode(SetShuffleModeRequest(
          shuffleMode: ShuffleModeMessage.values[
              min(ShuffleModeMessage.values.length - 1, shuffleMode.index)])),
      SetShuffleModeResponse(),
    );
  }

  @override
  Future<void> stop() => _lock.synchronized(() async {
        final player = _playerCompleter.value;
        if (!_playerDisposed.isCompleted) {
          _playerDisposed.complete();
        }
        if (player == null) {
          if (_playing) {
            _updatePosition();
            customEvent.add(_PlayingEvent(_playing = false));
          }
          if (_justAudioEvent.processingState != ProcessingStateMessage.idle) {
            _justAudioEvent = _justAudioEvent.copyWith(
              processingState: ProcessingStateMessage.idle,
            );
            customEvent.add(_justAudioEvent);
            _broadcastState();
          }
          return;
        }
        _updatePosition();
        customEvent.add(_PlayingEvent(_playing = false));
        _broadcastState();
        await cancelStreamSubscriptions();
        _playerCompleter = _ValueCompleter<AudioPlayerPlatform>();
        await _platform.disposePlayer(DisposePlayerRequest(id: player.id));
        _justAudioEvent = _justAudioEvent.copyWith(
          processingState: ProcessingStateMessage.idle,
        );
        // 同步通知 just_audio 进入 idle：若 stop() 来自系统/通知栏滑掉，
        // just_audio 得以失活为 _IdleAudioPlayer，避免滞留在已销毁播放器上死锁（#33）。
        customEvent.add(_justAudioEvent);
        _broadcastState();
      });

  Duration get currentPosition {
    if (_playing &&
        _justAudioEvent.processingState == ProcessingStateMessage.ready) {
      return Duration(
          milliseconds: (_justAudioEvent.updatePosition.inMilliseconds +
                  ((DateTime.now().millisecondsSinceEpoch -
                          _justAudioEvent.updateTime.millisecondsSinceEpoch) *
                      _speed))
              .toInt());
    } else {
      return _justAudioEvent.updatePosition;
    }
  }

  /// Jumps away from the current position by [offset].
  Future<void> _seekRelative(Duration offset) async {
    final duration = currentMediaItem?.duration;
    if (duration == null) return;
    var newPosition = currentPosition + offset;
    // Make sure we don't jump out of bounds.
    if (newPosition < Duration.zero) newPosition = Duration.zero;
    if (newPosition > duration) {
      newPosition = duration;
    }
    // Perform the jump via a seek.
    await _callPlayer(
      (p) => p.seek(SeekRequest(position: newPosition)),
      SeekResponse(),
    );
  }

  /// Begins or stops a continuous seek in [direction]. After it begins it will
  /// continue seeking forward or backward by 10 seconds within the audio, at
  /// intervals of 1 second in app time.
  void _seekContinuously(bool begin, int direction) {
    _seeker?.stop();
    if (begin) {
      final duration = currentMediaItem?.duration;
      if (duration == null) return;
      _seeker = _Seeker(this, Duration(seconds: 10 * direction),
          const Duration(seconds: 1), duration)
        ..start();
    }
  }

  void _broadcastStateIfActive() {
    if (_justAudioEvent.processingState != ProcessingStateMessage.idle) {
      _broadcastState();
    }
  }

  /// Broadcasts the current state to all clients.
  void _broadcastState() {
    // 播放出错时强制复位播放标志，避免通知栏仍显示"暂停"
    if (_justAudioEvent.errorCode != null && _playing) {
      _playing = false;
      customEvent.add(_PlayingEvent(false));
    }
    // audio_service 将单独的 play / pause 分别映射为 MUTE / MEDIA_RECORD。
    // 部分 Android 系统会丢弃 MUTE，导致通知栏只能暂停（#32）。标准的
    // PLAY_PAUSE 由 BaseAudioHandler.click 按当前播放状态分派。
    final control = _playing ? MediaControl.pause : MediaControl.play;
    final controls = [
      if (hasPrevious) MediaControl.skipToPrevious,
      if (defaultTargetPlatform == TargetPlatform.android)
        control.copyWith(action: MediaAction.playPause)
      else
        control,
      if (hasNext) MediaControl.skipToNext,
    ];
    playbackState.add(playbackState.nvalue!.copyWith(
      controls: controls,
      systemActions: {
        MediaAction.seek,
        MediaAction.seekForward,
        MediaAction.seekBackward,
      },
      androidCompactActionIndices: List.generate(controls.length, (i) => i)
          .where((i) => controls[i].action != MediaAction.stop)
          .toList(),
      processingState: _justAudioEvent.errorCode != null
          ? AudioProcessingState.error
          : const {
                ProcessingStateMessage.idle: AudioProcessingState.idle,
                ProcessingStateMessage.loading: AudioProcessingState.loading,
                ProcessingStateMessage.buffering:
                    AudioProcessingState.buffering,
                ProcessingStateMessage.ready: AudioProcessingState.ready,
                ProcessingStateMessage.completed:
                    AudioProcessingState.completed,
              }[_justAudioEvent.processingState] ??
              AudioProcessingState.idle,
      playing: _playing &&
          !{ProcessingStateMessage.idle, ProcessingStateMessage.completed}
              .contains(_justAudioEvent.processingState),
      updatePosition: currentPosition,
      bufferedPosition: _justAudioEvent.bufferedPosition,
      speed: _speed,
      queueIndex: _justAudioEvent.currentIndex,
      errorCode: _justAudioEvent.errorCode,
      errorMessage: _justAudioEvent.errorMessage,
    ));
  }
}

class _Seeker {
  final _PlayerAudioHandler handler;
  final Duration positionInterval;
  final Duration stepInterval;
  final Duration duration;
  bool _running = false;

  _Seeker(
    this.handler,
    this.positionInterval,
    this.stepInterval,
    this.duration,
  );

  Future<void> start() async {
    _running = true;
    while (_running) {
      Duration newPosition = handler.currentPosition + positionInterval;
      if (newPosition < Duration.zero) newPosition = Duration.zero;
      if (newPosition > duration) newPosition = duration;
      handler.seek(newPosition);
      await Future<dynamic>.delayed(stepInterval);
    }
  }

  void stop() {
    _running = false;
  }
}

extension _PlaybackEventMessageExtension on PlaybackEventMessage {
  PlaybackEventMessage copyWith({
    ProcessingStateMessage? processingState,
    DateTime? updateTime,
    Duration? updatePosition,
    Duration? bufferedPosition,
    Duration? duration,
    IcyMetadataMessage? icyMetadata,
    int? currentIndex,
    int? androidAudioSessionId,
  }) =>
      PlaybackEventMessage(
        processingState: processingState ?? this.processingState,
        updateTime: updateTime ?? this.updateTime,
        updatePosition: updatePosition ?? this.updatePosition,
        bufferedPosition: bufferedPosition ?? this.bufferedPosition,
        duration: duration ?? this.duration,
        icyMetadata: icyMetadata ?? this.icyMetadata,
        currentIndex: currentIndex ?? this.currentIndex,
        androidAudioSessionId:
            androidAudioSessionId ?? this.androidAudioSessionId,
      );
}

extension AudioSourceExtension on AudioSourceMessage {
  ConcatenatingAudioSourceMessage? findCat(String id) {
    final self = this;
    if (self is ConcatenatingAudioSourceMessage) {
      if (self.id == id) return self;
      return self.children
          .map((child) => child.findCat(id))
          .firstWhere((cat) => cat != null, orElse: () => null);
    } else if (self is LoopingAudioSourceMessage) {
      return self.child.findCat(id);
    } else {
      return null;
    }
  }

  List<IndexedAudioSourceMessage> get sequence {
    final self = this;
    if (self is ConcatenatingAudioSourceMessage) {
      return self.children.expand((child) => child.sequence).toList();
    } else if (self is LoopingAudioSourceMessage) {
      return List.generate(self.count, (i) => self.child.sequence)
          .expand((sequence) => sequence)
          .toList();
    } else {
      return [self as IndexedAudioSourceMessage];
    }
  }

  List<int> get shuffleIndices {
    final self = this;
    if (self is ConcatenatingAudioSourceMessage) {
      var offset = 0;
      final childIndicesList = <List<int>>[];
      for (final child in self.children) {
        final childIndices =
            child.shuffleIndices.map((i) => i + offset).toList();
        childIndicesList.add(childIndices);
        offset += childIndices.length;
      }
      final indices = <int>[];
      for (final index in self.shuffleOrder) {
        if (index < 0 || index >= childIndicesList.length) {
          // playlist 动态修改（clear/insertAll/removeRange）期间
          // shuffleOrder 可能暂时与 children 数量不同步，越界的索引
          // 直接跳过，避免 RangeError 破坏播放流程。
          continue;
        }
        indices.addAll(childIndicesList[index]);
      }
      return indices;
    } else if (self is LoopingAudioSourceMessage) {
      // TODO: This should combine indices of the children, like ConcatenatingAudioSource.
      // Also should be fixed in the plugin frontend.
      return List.generate(self.count, (i) => i);
    } else {
      return [0];
    }
  }
}

@immutable
class TrackInfo {
  final int? index;
  final Duration? duration;

  const TrackInfo(this.index, this.duration);

  @override
  bool operator ==(Object other) =>
      other is TrackInfo && index == other.index && duration == other.duration;

  @override
  int get hashCode => Object.hash(index, duration);

  @override
  String toString() => '($index, $duration)';
}

/// Backwards compatible extensions on rxdart's ValueStream
extension _ValueStreamExtension<T> on ValueStream<T> {
  /// Backwards compatible version of valueOrNull.
  T? get nvalue => hasValue ? value : null;
}

class _PlayingEvent {
  final bool playing;

  const _PlayingEvent(this.playing);
}

class _ValueCompleter<T> {
  final _completer = Completer<T>();
  T? value;

  void complete(T value) {
    this.value = value;
    _completer.complete(value);
  }

  Future<T> get future => _completer.future;
}
