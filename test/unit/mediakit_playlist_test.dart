import 'package:just_audio_media_kit/mediakit_player.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:test/test.dart';

UriAudioSourceMessage _uri(String id) => ProgressiveAudioSourceMessage(
      id: id,
      uri: 'https://example.com/$id.m4a',
    );

ConcatenatingAudioSourceMessage _concat(
  String id,
  List<AudioSourceMessage> children,
) =>
    ConcatenatingAudioSourceMessage(
      id: id,
      children: children,
      useLazyPreparation: true,
      shuffleOrder: List.generate(children.length, (i) => i),
    );

void main() {
  group('MediaKitPlayer.flattenAudioSourceMessages', () {
    test('单曲源原样返回', () {
      final single = _uri('a');
      expect(
        MediaKitPlayer.flattenAudioSourceMessages(single)
            .map((e) => e.id)
            .toList(),
        ['a'],
      );
    });

    test('递归展平嵌套 ConcatenatingAudioSourceMessage', () {
      // 模拟 just_audio 0.10 将应用层 playlist 包裹在根 ConcatenatingAudioSource 内
      final root = _concat('root', [
        _concat('app', [
          _uri('1'),
          _concat('nested', [_uri('2'), _uri('3')]),
        ]),
        _uri('4'),
      ]);
      expect(
        MediaKitPlayer.flattenAudioSourceMessages(root)
            .map((e) => e.id)
            .toList(),
        ['1', '2', '3', '4'],
      );
    });

    test('空嵌套播放列表返回空列表', () {
      final root = _concat('root', [_concat('app', const [])]);
      expect(MediaKitPlayer.flattenAudioSourceMessages(root), isEmpty);
    });
  });

  group('MediaKitPlayer.clampPlaylistIndex', () {
    test('空列表统一归零，非空列表钳制在合法区间', () {
      expect(MediaKitPlayer.clampPlaylistIndex(0, 0), 0);
      expect(MediaKitPlayer.clampPlaylistIndex(3, 0), 0);
      expect(MediaKitPlayer.clampPlaylistIndex(-1, 0), 0);
      expect(MediaKitPlayer.clampPlaylistIndex(-2, 3), 0);
      expect(MediaKitPlayer.clampPlaylistIndex(1, 3), 1);
      expect(MediaKitPlayer.clampPlaylistIndex(5, 3), 2);
    });
  });

  group('MediaKitPlayer insertAll 索引与移动规划', () {
    List<String> simulateInsertAll(
      List<String> initial,
      int requestIndex,
      List<String> items,
    ) {
      final list = List<String>.of(initial);
      var insertIndex =
          MediaKitPlayer.clampInsertIndex(requestIndex, list.length);
      for (final item in items) {
        list.add(item);
        final move = MediaKitPlayer.computeInsertMove(
          insertIndex: insertIndex,
          newLength: list.length,
        );
        if (move != null) {
          // 模拟 mpv playlist-move(from, to)（from > to 时移到 to 之前）
          final moved = list.removeAt(move.from);
          list.insert(move.to, moved);
        }
        insertIndex++;
      }
      return list;
    }

    test('头部/中部批量插入保持顺序且不越界', () {
      expect(simulateInsertAll(['a', 'b'], 0, ['x', 'y']), ['x', 'y', 'a', 'b']);
      expect(simulateInsertAll(['a', 'b'], 1, ['x', 'y']), ['a', 'x', 'y', 'b']);
    });

    test('尾部追加及越界索引钳制到合法范围', () {
      expect(simulateInsertAll(['a', 'b'], 2, ['x', 'y']), ['a', 'b', 'x', 'y']);
      expect(
          simulateInsertAll(['a', 'b'], 99, ['x', 'y']), ['a', 'b', 'x', 'y']);
      expect(
          simulateInsertAll(['a', 'b'], -5, ['x', 'y']), ['x', 'y', 'a', 'b']);
      expect(simulateInsertAll([], 0, ['x', 'y']), ['x', 'y']);
    });
  });

  group('MediaKitPlayer.clampRemoveRange', () {
    List<String> simulateRemoveRange(
      List<String> initial,
      int startIndex,
      int endIndex,
    ) {
      final list = List<String>.of(initial);
      final range =
          MediaKitPlayer.clampRemoveRange(startIndex, endIndex, list.length);
      for (var i = 0; i < range.count; i++) {
        list.removeAt(range.start);
      }
      return list;
    }

    test('负起点、超尾界与空区间均被安全钳制', () {
      expect(MediaKitPlayer.clampRemoveRange(1, 3, 5), (start: 1, count: 2));
      expect(MediaKitPlayer.clampRemoveRange(-2, 2, 5), (start: 0, count: 2));
      expect(MediaKitPlayer.clampRemoveRange(3, 10, 5), (start: 3, count: 2));
      expect(MediaKitPlayer.clampRemoveRange(5, 8, 5), (start: 5, count: 0));
      expect(MediaKitPlayer.clampRemoveRange(3, 1, 5), (start: 3, count: 0));
      expect(MediaKitPlayer.clampRemoveRange(0, 3, 0), (start: 0, count: 0));
    });

    test('按钳制后的 start 循环移除不会因负 startIndex 越界', () {
      expect(simulateRemoveRange(['a', 'b', 'c', 'd'], -2, 2), ['c', 'd']);
      expect(simulateRemoveRange(['a', 'b', 'c', 'd'], 1, 3), ['a', 'd']);
      expect(simulateRemoveRange(['a', 'b', 'c', 'd'], 2, 99), ['a', 'b']);
      expect(simulateRemoveRange([], 0, 5), isEmpty);
    });
  });
}
