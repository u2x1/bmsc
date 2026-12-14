import 'package:bmsc/api/bilibili.dart';
import 'package:bmsc/service/shared_preferences_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:test/test.dart';

import '../helpers/fake_http_adapter.dart';

/// durl 回退解析测试：老视频 playurl 只返回 durl（渐进式 MP4），
/// 没有 dash。此前只解析 dash.audio 导致这类视频完全无法播放（#30）。
void main() {
  setUpAll(() {
    SharedPreferences.setMockInitialValues({});
  });

  late BilibiliAPI api;
  late FakeHttpAdapter adapter;

  setUp(() async {
    adapter = FakeHttpAdapter();
    api = BilibiliAPI(enableConnectivity: false);
    api.noNetwork = false;
    api.dio.httpClientAdapter = adapter;
    await SharedPreferencesService.setAccessToken('');
    adapter.onPath('/x/web-interface/nav', _navRoute());
  });

  tearDown(() {
    api.dio.close(force: true);
  });

  group('playurl durl 回退（无 dash 的老视频）', () {
    test('web playurl：dash 缺失时解析 durl 首段为可播放流', () async {
      adapter.onPath('/x/player/wbi/playurl', {
        'body': {
          'code': 0,
          'message': '0',
          'data': {
            'quality': 16,
            'format': 'mp4',
            'video_codecid': 7,
            'durl': [
              {
                'order': 1,
                'length': 194096,
                'size': 15026674,
                'url': 'https://cdn.example.com/old-video.mp4?e=1',
                'backup_url': [
                  'https://backup.example.com/old-video.mp4?e=1',
                ],
              },
            ],
          },
        },
      });

      final audio = await api.getAudio('BV1xxx', 123);
      expect(audio, isNotNull);
      expect(audio, hasLength(1));
      expect(audio!.first.baseUrl,
          'https://cdn.example.com/old-video.mp4?e=1');
      expect(audio.first.backupUrl,
          contains('https://backup.example.com/old-video.mp4?e=1'));
      expect(audio.first.id, 16);
      expect(audio.first.mimeType, 'audio/mp4');
      expect(audio.first.bandwidth, greaterThan(0));
    });

    test('web playurl：dash 存在但无 audio 时回退 durl', () async {
      adapter.onPath('/x/player/wbi/playurl', {
        'body': {
          'code': 0,
          'message': '0',
          'data': {
            'quality': 16,
            'dash': {
              'duration': 194,
              'min_buffer_time': 1.0,
              'video': <dynamic>[],
              'audio': <dynamic>[],
            },
            'durl': [
              {'url': 'https://cdn.example.com/fallback.mp4'},
            ],
          },
        },
      });

      final audio = await api.getAudio('BV1xxx', 123);
      expect(audio, hasLength(1));
      expect(audio!.first.baseUrl, 'https://cdn.example.com/fallback.mp4');
    });

    test('dash 与 durl 都缺失仍返回 null', () async {
      adapter.onPath('/x/player/wbi/playurl', {
        'body': {
          'code': 0,
          'message': '0',
          'data': {'from': 'local', 'durl': <dynamic>[]},
        },
      });
      expect(await api.getAudio('BV1xxx', 123), isNull);
    });

    test('App playurl 同样回退 durl', () async {
      await SharedPreferencesService.setAccessTokenPlatform('android');
      adapter.onPath('/x/player/playurl', {
        'body': {
          'code': 0,
          'message': '0',
          'data': {
            'quality': 16,
            'format': 'mp4',
            'durl': [
              {'url': 'https://cdn.example.com/app-durl.mp4'},
            ],
          },
        },
      });
      final audio = await api.getAudioApp('BV1xxx', 123,
          accessToken: 'tok', buvid: 'XY1234567890');
      expect(audio, hasLength(1));
      expect(audio!.first.baseUrl, 'https://cdn.example.com/app-durl.mp4');
    });
  });
}

Map<String, dynamic> _navRoute() => {
      'body': {
        'code': 0,
        'message': '0',
        'data': {
          'wbi_img': {
            'img_url':
                'https://i0.hdslb.com/bfs/wbi/7cd084941338484aae1ad9425b84077c4932caff0ff746eab6f01bf08b70ac45.png',
            'sub_url':
                'https://i0.hdslb.com/bfs/wbi/7cd084941338484aae1ad9425b84077c4932caff0ff746eab6f01bf08b70ac45sub.png',
          },
        },
      },
    };
