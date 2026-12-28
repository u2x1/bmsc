import 'dart:async';
import 'dart:io';

import 'package:audio_service_platform_interface/audio_service_platform_interface.dart'
    as media;
import 'package:audio_service_platform_interface/no_op_audio_service.dart';
import 'package:bmsc/audio/just_audio_background_custom.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:test/test.dart';

class _Paths extends PathProviderPlatform {
  final String path;
  _Paths(this.path);

  @override
  Future<String> getTemporaryPath() async => path;

  @override
  Future<String> getApplicationSupportPath() async => path;
}

class _MediaService extends NoOpAudioService {
  late media.AudioHandlerCallbacks controls;
  final states = StreamController<media.PlaybackStateMessage>.broadcast();
  Completer<void> stopped = Completer<void>();
  bool started = false;

  void reset() {
    stopped = Completer<void>();
    started = false;
  }

  @override
  void setHandlerCallbacks(media.AudioHandlerCallbacks callbacks) {
    controls = callbacks;
  }

  @override
  Future<void> setState(media.SetStateRequest request) async {
    if (request.state.playing) started = true;
    states.add(request.state);
  }

  @override
  Future<void> stopService(media.StopServiceRequest request) async {
    if (started && !stopped.isCompleted) stopped.complete();
  }
}

class _Player extends AudioPlayerPlatform {
  _Player({this.hangConcatenating = false}) : super('test');
  final bool hangConcatenating;
  final calls = <String>[];

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream =>
      Stream.value(PlaybackEventMessage(
        processingState: ProcessingStateMessage.ready,
        updateTime: DateTime.now(),
        updatePosition: const Duration(seconds: 42),
        bufferedPosition: const Duration(minutes: 1),
        duration: const Duration(minutes: 3),
        icyMetadata: null,
        currentIndex: 0,
        androidAudioSessionId: null,
      ));

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    calls.add('load');
    return LoadResponse(duration: const Duration(minutes: 3));
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async {
    calls.add('play');
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    calls.add('pause');
    return PauseResponse();
  }

  @override
  Future<ConcatenatingInsertAllResponse> concatenatingInsertAll(
      ConcatenatingInsertAllRequest request) async {
    calls.add('insertAll');
    if (hangConcatenating) {
      return Completer<ConcatenatingInsertAllResponse>().future;
    }
    return ConcatenatingInsertAllResponse();
  }

  @override
  Future<ConcatenatingRemoveRangeResponse> concatenatingRemoveRange(
      ConcatenatingRemoveRangeRequest request) async {
    calls.add('removeRange');
    return ConcatenatingRemoveRangeResponse();
  }
}

class _Platform extends JustAudioPlatform {
  bool hangConcatenating = false;
  late _Player player = _Player();
  int initCount = 0;

  void reset({bool hangConcatenating = false}) {
    this.hangConcatenating = hangConcatenating;
    initCount = 0;
    player = _Player(hangConcatenating: hangConcatenating);
  }

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    initCount++;
    if (initCount > 1) {
      player = _Player(hangConcatenating: hangConcatenating);
    }
    return player;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(
      DisposePlayerRequest request) async {
    player.calls.add('dispose');
    return DisposePlayerResponse();
  }
}

void main() {
  late Directory tempDir;
  late _MediaService service;
  late _Platform platform;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('bmsc-media-');
    PathProviderPlatform.instance = _Paths(tempDir.path);
    service = _MediaService();
    platform = _Platform();
    media.AudioServicePlatform.instance = service;
    JustAudioPlatform.instance = platform;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await JustAudioBackground.init();
  });

  tearDownAll(() async {
    debugDefaultTargetPlatformOverride = null;
    await service.states.close();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  setUp(() async {
    await JustAudioPlatform.instance
        .disposeAllPlayers(DisposeAllPlayersRequest());
    service.reset();
    platform.reset();
  });

  test('Android 通知栏使用标准媒体键，暂停恢复沿用同一播放器，停止时退出服务（#32）', () async {
    final ready = service.states.stream.firstWhere(
        (s) => s.processingState == media.AudioProcessingStateMessage.ready);
    final player =
        await JustAudioPlatform.instance.init(InitRequest(id: 'test'));
    await ready;
    final started = service.states.stream.firstWhere((s) => s.playing);
    await player.play(PlayRequest());
    final pauseControl = (await started).controls.single;
    expect(pauseControl.action, media.MediaActionMessage.playPause);
    expect(pauseControl.label, 'Pause');

    final paused = service.states.stream.firstWhere((s) => !s.playing);
    const click = media.ClickRequest(button: media.MediaButtonMessage.media);
    await service.controls.click(click);
    final state = await paused;
    expect(state.controls.single.action, media.MediaActionMessage.playPause);
    expect(state.controls.single.label, 'Play');
    expect(service.stopped.isCompleted, isFalse);
    final resumed = service.states.stream.firstWhere((s) => s.playing);
    await service.controls.click(click);
    final diff = (await resumed).updatePosition - state.updatePosition;
    expect(diff.inMilliseconds, inInclusiveRange(0, 100));
    expect(platform.player.calls, ['play', 'pause', 'play']);

    await JustAudioPlatform.instance
        .disposePlayer(DisposePlayerRequest(id: 'test'));
    await service.stopped.future;
    expect(platform.player.calls.last, 'dispose');
  }, timeout: const Timeout(Duration(seconds: 5)));

  test('外部触发 stop 后向 just_audio 广播 idle，后续队列操作不死锁且可恢复播放（#33）', () async {
    final player =
        await JustAudioPlatform.instance.init(InitRequest(id: 'test-stop'));
    final rootSource = ConcatenatingAudioSourceMessage(
      id: 'playlist',
      children: [
        ProgressiveAudioSourceMessage(
          id: 'item-1',
          uri: 'https://example.com/1.m4a',
          tag: const MediaItem(id: '1', title: 'Track 1'),
        ),
      ],
      useLazyPreparation: true,
      shuffleOrder: [0],
    );
    await player.load(LoadRequest(audioSourceMessage: rootSource));
    await player.play(PlayRequest());

    // 模拟系统/通知栏滑掉直接调用 AudioHandler.stop()
    final idleEvent = player.playbackEventMessageStream
        .firstWhere((e) => e.processingState == ProcessingStateMessage.idle);
    await service.controls.stop(const media.StopRequest());
    expect((await idleEvent).processingState, ProcessingStateMessage.idle);

    // 外部 stop 之后 pause / 队列操作均应立即返回，绝不永久挂死
    await player.pause(PauseRequest()).timeout(const Duration(seconds: 1));
    await player
        .concatenatingInsertAll(ConcatenatingInsertAllRequest(
          id: 'playlist',
          index: 1,
          children: [
            ProgressiveAudioSourceMessage(
              id: 'item-2',
              uri: 'https://example.com/2.m4a',
              tag: const MediaItem(id: '2', title: 'Track 2'),
            ),
          ],
          shuffleOrder: [0, 1],
        ))
        .timeout(const Duration(seconds: 1));
    await player
        .concatenatingRemoveRange(ConcatenatingRemoveRangeRequest(
          id: 'playlist',
          startIndex: 0,
          endIndex: 1,
          shuffleOrder: [0],
        ))
        .timeout(const Duration(seconds: 1));

    // 再次播放时应自动重建底层播放器并重载当前源恢复正常
    await player.play(PlayRequest()).timeout(const Duration(seconds: 1));
    expect(platform.initCount, 2);
    expect(platform.player.calls, containsAllInOrder(['load', 'play']));

    await JustAudioPlatform.instance
        .disposePlayer(DisposePlayerRequest(id: 'test-stop'));
  }, timeout: const Timeout(Duration(seconds: 5)));

  test('底层队列变更因 ExoPlayer release 永不回调时，dispose 立即解除挂起（#33）', () async {
    platform.reset(hangConcatenating: true);
    final player =
        await JustAudioPlatform.instance.init(InitRequest(id: 'test-hang'));
    final rootSource = ConcatenatingAudioSourceMessage(
      id: 'playlist',
      children: [
        ProgressiveAudioSourceMessage(
          id: 'item-1',
          uri: 'https://example.com/1.m4a',
          tag: const MediaItem(id: '1', title: 'Track 1'),
        ),
      ],
      useLazyPreparation: true,
      shuffleOrder: [0],
    );
    await player.load(LoadRequest(audioSourceMessage: rootSource));

    // 发起一个底层永不回调的 insertAll（模拟 ExoPlayer.release 丢弃回调）
    final inflightInsert = player.concatenatingInsertAll(
      ConcatenatingInsertAllRequest(
        id: 'playlist',
        index: 1,
        children: [
          ProgressiveAudioSourceMessage(
            id: 'item-2',
            uri: 'https://example.com/2.m4a',
            tag: const MediaItem(id: '2', title: 'Track 2'),
          ),
        ],
        shuffleOrder: [0, 1],
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await JustAudioPlatform.instance
        .disposePlayer(DisposePlayerRequest(id: 'test-hang'));

    // dispose 必须立刻唤醒在途的 insertAll，避免永久锁死 ConcatenatingAudioSource._lock
    await inflightInsert.timeout(const Duration(seconds: 1));
  }, timeout: const Timeout(Duration(seconds: 5)));
}
