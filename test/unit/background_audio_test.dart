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
  final stopped = Completer<void>();
  bool started = false;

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
    if (started) stopped.complete();
  }
}

class _Player extends AudioPlayerPlatform {
  _Player() : super('test');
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
  Future<PlayResponse> play(PlayRequest request) async {
    calls.add('play');
    return PlayResponse();
  }

  @override
  Future<PauseResponse> pause(PauseRequest request) async {
    calls.add('pause');
    return PauseResponse();
  }
}

class _Platform extends JustAudioPlatform {
  final player = _Player();

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async => player;

  @override
  Future<DisposePlayerResponse> disposePlayer(
      DisposePlayerRequest request) async {
    player.calls.add('dispose');
    return DisposePlayerResponse();
  }
}

void main() {
  test('Android 通知栏使用标准媒体键，暂停恢复沿用同一播放器，停止时退出服务（#32）', () async {
    final dir = await Directory.systemTemp.createTemp('bmsc-media-');
    addTearDown(() => dir.delete(recursive: true));
    PathProviderPlatform.instance = _Paths(dir.path);
    final service = _MediaService();
    final platform = _Platform();
    media.AudioServicePlatform.instance = service;
    JustAudioPlatform.instance = platform;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await JustAudioBackground.init();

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
    await service.states.close();
  }, timeout: const Timeout(Duration(seconds: 5)));
}
