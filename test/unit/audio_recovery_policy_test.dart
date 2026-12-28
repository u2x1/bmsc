import 'package:bmsc/audio/audio_recovery_policy.dart';
import 'package:test/test.dart';

void main() {
  group('AudioRecoveryPolicy', () {
    test('退避为 1/2/4 秒，同一源最多快速恢复三次', () {
      final policy = AudioRecoveryPolicy();
      final source = Object();

      final first = policy.schedule(source)!;
      expect(first.delay, const Duration(seconds: 1));
      expect(policy.consume(first), isTrue);
      final second = policy.schedule(source)!;
      expect(second.delay, const Duration(seconds: 2));
      expect(policy.consume(second), isTrue);
      final third = policy.schedule(source)!;
      expect(third.delay, const Duration(seconds: 4));
      expect(policy.consume(third), isTrue);

      expect(policy.schedule(source), isNull);
      expect(policy.attemptsFor(source), 3);
    });

    test('重复错误事件不会并发安排恢复，任务只能消费一次', () {
      final policy = AudioRecoveryPolicy();
      final source = Object();
      final task = policy.schedule(source)!;

      expect(policy.schedule(source), isNull);
      expect(policy.isPending(source), isTrue);
      expect(policy.consume(task), isTrue);
      expect(policy.consume(task), isFalse);
      expect(policy.isPending(source), isFalse);
    });

    test('切歌使退避中的旧任务失效，不影响新源', () {
      final policy = AudioRecoveryPolicy();
      final oldSource = Object();
      final newSource = Object();
      final oldTask = policy.schedule(oldSource)!;

      policy.invalidatePending();
      final newTask = policy.schedule(newSource)!;

      expect(policy.consume(oldTask), isFalse);
      expect(policy.consume(newTask), isTrue);
    });

    test('await 后可识别已被新任务取代的旧恢复', () {
      final policy = AudioRecoveryPolicy();
      final oldSource = Object();
      final newSource = Object();
      final oldTask = policy.schedule(oldSource)!;
      expect(policy.consume(oldTask), isTrue);

      final newTask = policy.schedule(newSource)!;
      expect(policy.isCurrent(oldTask), isFalse);
      expect(policy.isCurrent(newTask), isTrue);
    });

    test('克隆源继承尝试次数，稳定播放或手动重试可重置', () {
      final policy = AudioRecoveryPolicy();
      final oldSource = Object();
      final freshSource = Object();
      final task = policy.schedule(oldSource)!;
      expect(policy.consume(task), isTrue);

      policy.inheritAttempt(oldSource, freshSource);
      expect(policy.attemptsFor(freshSource), 1);
      final second = policy.schedule(freshSource)!;
      expect(second.delay, const Duration(seconds: 2));
      expect(policy.consume(second), isTrue);

      policy.reset(freshSource);
      expect(policy.attemptsFor(freshSource), 0);
      expect(policy.schedule(freshSource)!.delay, const Duration(seconds: 1));
    });
  });

  group('PlaybackStallDetector', () {
    test('加载或缓冲态进度连续停滞达到阈值时触发一次解卡（含曲中停滞）', () {
      final detector = PlaybackStallDetector(thresholdTicks: 4);
      final source = Object();
      const midPos = Duration(minutes: 1, seconds: 23);

      expect(
        detector.check(
          playing: true,
          stalledState: true,
          source: source,
          position: midPos,
        ),
        isFalse,
      );
      expect(
        detector.check(
          playing: true,
          stalledState: true,
          source: source,
          position: midPos,
        ),
        isFalse,
      );
      expect(
        detector.check(
          playing: true,
          stalledState: true,
          source: source,
          position: midPos,
        ),
        isFalse,
      );
      expect(
        detector.check(
          playing: true,
          stalledState: true,
          source: source,
          position: midPos,
        ),
        isTrue,
      );
    });

    test('克隆替换源继承已救过标记，断网不无限重载；进度推进后重新武装', () {
      final detector = PlaybackStallDetector(thresholdTicks: 2);
      final oldSource = Object();
      final freshSource = Object();
      const pos = Duration(seconds: 30);

      detector.markRescued(oldSource, freshSource);
      for (var i = 0; i < 4; i++) {
        expect(
          detector.check(
            playing: true,
            stalledState: true,
            source: freshSource,
            position: pos,
          ),
          isFalse,
        );
      }

      // 播放恢复前进后清除已救过标记
      expect(
        detector.check(
          playing: true,
          stalledState: false,
          source: freshSource,
          position: const Duration(seconds: 35),
        ),
        isFalse,
      );

      // 数小时后再次卡住仍能触发解卡
      expect(
        detector.check(
          playing: true,
          stalledState: true,
          source: freshSource,
          position: const Duration(seconds: 35),
        ),
        isFalse,
      );
      expect(
        detector.check(
          playing: true,
          stalledState: true,
          source: freshSource,
          position: const Duration(seconds: 35),
        ),
        isTrue,
      );
    });

    test('暂停、切歌与正常播放不误触发，retainOnly 清理已移除源', () {
      final detector = PlaybackStallDetector(thresholdTicks: 2);
      final srcA = Object();
      final srcB = Object();

      expect(
        detector.check(
          playing: true,
          stalledState: true,
          source: srcA,
          position: Duration.zero,
        ),
        isFalse,
      );
      // 暂停清零计数
      expect(
        detector.check(
          playing: false,
          stalledState: true,
          source: srcA,
          position: Duration.zero,
        ),
        isFalse,
      );
      expect(
        detector.check(
          playing: true,
          stalledState: true,
          source: srcA,
          position: Duration.zero,
        ),
        isFalse,
      );
      // 切到新源重新计数
      expect(
        detector.check(
          playing: true,
          stalledState: true,
          source: srcB,
          position: Duration.zero,
        ),
        isFalse,
      );
      expect(
        detector.check(
          playing: true,
          stalledState: true,
          source: srcB,
          position: Duration.zero,
        ),
        isTrue,
      );

      detector.markRescued(srcB);
      detector.retainOnly((s) => !identical(s, srcB));
      expect(
        detector.check(
          playing: true,
          stalledState: true,
          source: srcB,
          position: Duration.zero,
        ),
        isFalse,
      );
      expect(
        detector.check(
          playing: true,
          stalledState: true,
          source: srcB,
          position: Duration.zero,
        ),
        isTrue,
      );
    });
  });
}
