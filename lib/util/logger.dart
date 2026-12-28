import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';

import '../service/shared_preferences_service.dart';

class LoggerUtils {
  static const String _loggingEnabledKey = 'logging_enabled';
  static const String _loggingLevelKey = 'logging_level';
  static final List<LogRecord> _logs = [];

  /// 内存日志上限：日志只存内存，开启后长时间播放（每次代理请求、每 5 秒
  /// 进度保存都会记一条）会无限增长。超限时成批丢弃最早的记录，避免
  /// 每条都挪动列表，也减少日志页多选范围（按下标）错位的次数
  static const int _maxLogs = 6000;
  static const int _trimBatch = 1000;
  static final _logStream = StreamController<LogRecord>.broadcast();
  static final Queue<LogRecord> _pendingStreamRecords = Queue<LogRecord>();
  static bool _isDrainingStreamRecords = false;
  static bool _isLoggingEnabled = kDebugMode;

  static Future<void> init() async {
    final prefs = await SharedPreferencesService.instance;
    _isLoggingEnabled = prefs.getBool(_loggingEnabledKey) ?? kDebugMode;
    Logger.root.level = Level.ALL;
    final levelName = prefs.getString(_loggingLevelKey);
    if (levelName != null) {
      // 持久化的级别名与未来 logging 包版本不符时回退 ALL，
      // 否则 firstWhere 抛 StateError 直接崩在启动路径
      Logger.root.level = Level.LEVELS
              .where((e) => e.name == levelName)
              .firstOrNull ??
          Level.ALL;
    }

    Logger.root.onRecord.listen((record) {
      if (!_isLoggingEnabled) return;
      _logs.add(record);
      if (_logs.length > _maxLogs) _logs.removeRange(0, _trimBatch);
      _enqueueStreamRecord(record);

      if (!kDebugMode) {
        return;
      }
      // Logger.root's controller is synchronous, and main()'s zone hook turns
      // print() into another log call. Print from the root zone so the hook
      // doesn't capture our own console output and re-enter Logger.root.
      Zone.root.run(() {
        debugPrint(
            '${record.level.name}: ${record.time}: ${record.loggerName}: ${record.message}');
        if (record.error != null) {
          debugPrint('Error: ${record.error}');
        }
        if (record.stackTrace != null) {
          debugPrint('Stack trace:\n${record.stackTrace}');
        }
      });
    });
  }

  /// Broadcast after the current log call completes. Adding directly inside
  /// the synchronous root listener can throw if a stream listener logs while
  /// _logStream is still firing.
  static void _enqueueStreamRecord(LogRecord record) {
    _pendingStreamRecords.add(record);
    if (_isDrainingStreamRecords) return;
    scheduleMicrotask(_drainStreamRecords);
  }

  static void _drainStreamRecords() {
    if (_isDrainingStreamRecords) return;
    _isDrainingStreamRecords = true;
    try {
      while (_pendingStreamRecords.isNotEmpty) {
        if (_logStream.isClosed) {
          _pendingStreamRecords.clear();
          break;
        }
        _logStream.add(_pendingStreamRecords.removeFirst());
      }
    } finally {
      _isDrainingStreamRecords = false;
    }
  }

  static Logger getLogger(String module) {
    return Logger(module);
  }

  static List<LogRecord> get logs => _logs;
  static Stream<LogRecord> get logStream => _logStream.stream;

  /// 将日志格式化为纯文本（按时间正序），可传入子集（如选中范围）。
  static String formatLogs([Iterable<LogRecord>? records]) {
    final buffer = StringBuffer();
    for (final record in records ?? _logs) {
      buffer.writeln(
          '${record.time} [${record.level.name}] [${record.loggerName}] ${record.message}');
      if (record.error != null) {
        buffer.writeln('Error: ${record.error}');
      }
      if (record.stackTrace != null) {
        buffer.writeln('Stack trace:\n${record.stackTrace}');
      }
    }
    return buffer.toString();
  }

  static void clear() {
    _logs.clear();
  }

  static bool get isLoggingEnabled => _isLoggingEnabled;

  static Future<void> setLoggingEnabled(bool value) async {
    _isLoggingEnabled = value;
    final prefs = await SharedPreferencesService.instance;
    await prefs.setBool(_loggingEnabledKey, value);
  }

  static Future<void> setLoggingLevel(Level level) async {
    Logger.root.level = level;
    final prefs = await SharedPreferencesService.instance;
    await prefs.setString(_loggingLevelKey, level.name);
  }

  static Future<void> dispose() async {
    _logStream.close();
  }
}
