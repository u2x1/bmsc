/// 同一播放源的恢复任务状态。与播放器实现解耦，便于确定性地测试
/// 重试上限、退避、重复错误事件及切歌后的失效处理。
class AudioRecoveryPolicy {
  static const maxAttempts = 3;
  static const _delays = [
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 4),
  ];

  final Map<Object, int> _attempts = {};
  final Map<Object, int> _pending = {};
  int _generation = 0;

  /// 为 [source] 安排一次恢复；已有待执行任务或达到上限时返回 null。
  AudioRecoveryTask? schedule(Object source) {
    if (_pending.containsKey(source)) return null;
    final attempt = attemptsFor(source) + 1;
    if (attempt > maxAttempts) return null;

    _attempts[source] = attempt;
    final token = ++_generation;
    _pending[source] = token;
    return AudioRecoveryTask(
      source: source,
      attempt: attempt,
      delay: _delays[attempt - 1],
      token: token,
    );
  }

  /// 定时器触发时消费任务。重复触发、旧任务及切歌后的任务均返回 false。
  bool consume(AudioRecoveryTask task) {
    if (_pending[task.source] != task.token) return false;
    _pending.remove(task.source);
    return isCurrent(task);
  }

  /// 执行中的恢复在 await 后复核时效性。
  bool isCurrent(AudioRecoveryTask task) => task.token == _generation;

  bool isPending(Object source) => _pending.containsKey(source);

  int attemptsFor(Object source) => _attempts[source] ?? 0;

  /// 克隆源继承旧源已尝试次数，避免每次换源都重新获得三次机会。
  void inheritAttempt(Object from, Object to) {
    final attempt = _attempts[from];
    if (attempt != null) _attempts[to] = attempt;
  }

  /// 用户手动重试或恢复后稳定播放时，允许重新计数。
  void reset(Object source) => _attempts.remove(source);

  /// 真实切歌/队列变化后使所有退避及在途恢复失效。
  void invalidatePending() {
    _generation++;
    _pending.clear();
  }
}

class AudioRecoveryTask {
  final Object source;
  final int attempt;
  final Duration delay;
  final int token;

  const AudioRecoveryTask({
    required this.source,
    required this.attempt,
    required this.delay,
    required this.token,
  });
}

/// 播放停滞检测器（纯逻辑，供 Android 看门狗检测长时间缓冲/加载卡死并便于单测）。
///
/// 当 `playing == true` 且处于加载/缓冲态且进度连续 [thresholdTicks] 次未推进时
/// 返回 `true` 触发重载解卡。同一源实例在取得新进度前最多解卡一次，避免慢网络
/// 反复打断；一旦进度前进即清除记录并重新武装，长时间播放数小时后再次卡住仍可恢复。
class PlaybackStallDetector {
  final int thresholdTicks;
  Object? _lastSource;
  Duration? _lastPosition;
  int _stallTicks = 0;
  final Set<Object> _rescuedSources = {};

  PlaybackStallDetector({this.thresholdTicks = 4});

  /// 清理已离开播放列表的源引用，防止集合滞留旧对象。
  void retainOnly(bool Function(Object source) keep) {
    _rescuedSources.removeWhere((s) => !keep(s));
  }

  /// 源进入解卡重载时打标；克隆新源同步继承，避免断网时无限循环重载。
  void markRescued(Object source, [Object? replacement]) {
    _rescuedSources.add(source);
    if (replacement != null) _rescuedSources.add(replacement);
  }

  /// 每次周期巡检调用；返回 `true` 表示已确认停滞且允许解卡。
  bool check({
    required bool playing,
    required bool stalledState,
    required Object? source,
    required Duration position,
  }) {
    if (!playing || source == null) {
      _resetTick();
      return false;
    }
    final sameSource = identical(source, _lastSource);
    final progressed =
        sameSource && _lastPosition != null && position > _lastPosition!;
    if (progressed) {
      _stallTicks = 0;
      _lastPosition = position;
      _rescuedSources.remove(source);
      return false;
    }
    if (!stalledState) {
      _stallTicks = 0;
      _lastSource = source;
      _lastPosition = position;
      if (position > Duration.zero) {
        _rescuedSources.remove(source);
      }
      return false;
    }
    if (!sameSource || _lastPosition != position) {
      _lastSource = source;
      _lastPosition = position;
      _stallTicks = 1;
      return false;
    }
    _stallTicks++;
    if (_stallTicks >= thresholdTicks && !_rescuedSources.contains(source)) {
      _stallTicks = 0;
      return true;
    }
    return false;
  }

  void _resetTick() {
    _stallTicks = 0;
    _lastSource = null;
    _lastPosition = null;
  }
}
