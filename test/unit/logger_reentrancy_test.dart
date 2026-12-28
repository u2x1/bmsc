// ignore_for_file: avoid_print
// 回归测试需要真实调用 print() 以触发 main() 的 zone print hook
import 'dart:async';

import 'package:bmsc/util/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:test/test.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LoggerUtils.clear();
  });

  test('zone 内初始化时调试输出不会被 print hook 再次记入日志', () async {
    final errors = <Object>[];
    final log = LoggerUtils.getLogger('logger_test');
    final done = Completer<void>();

    // 与 main.dart 一致：LoggerUtils.init() 必须在带 print hook 的 zone 内
    // 调用，否则 Logger.root.onRecord 绑定的是外层 zone，无法复现重入。
    runZonedGuarded(
      () async {
        await LoggerUtils.init();
        log.info('hello');
        print('raw print');
        if (!done.isCompleted) done.complete();
      },
      (error, stack) {
        errors.add(error);
        if (!done.isCompleted) done.complete();
      },
      zoneSpecification: ZoneSpecification(
        print: (self, parent, zone, line) {
          parent.print(zone, line);
          log.info('[print] $line');
        },
      ),
    );

    await done.future;
    await Future<void>.delayed(Duration.zero);
    expect(errors, isEmpty);
    expect(
      LoggerUtils.logs.where((r) => r.message == 'hello'),
      hasLength(1),
    );
    expect(
      LoggerUtils.logs
          .where((r) => r.message.startsWith('[print]'))
          .map((r) => r.message),
      ['[print] raw print'],
    );
  });

  test('日志流监听器内再次打日志不会触发重入异常', () async {
    await LoggerUtils.init();

    final log = LoggerUtils.getLogger('logger_test_stream');
    final errors = <Object>[];
    final seen = <String>[];
    late StreamSubscription<dynamic> sub;

    await runZonedGuarded(
      () async {
        sub = LoggerUtils.logStream.listen((record) {
          seen.add(record.message);
          if (record.message == 'trigger') {
            log.info('from-listener');
          }
        });
        log.info('trigger');
        await Future<void>.delayed(Duration.zero);
        await sub.cancel();
      },
      (error, stack) => errors.add(error),
    );

    expect(errors, isEmpty);
    expect(seen, containsAllInOrder(['trigger', 'from-listener']));
  });

  test('重复调用 LoggerUtils.init 不会叠加监听导致重复记录', () async {
    await LoggerUtils.init();
    await LoggerUtils.init();

    final log = LoggerUtils.getLogger('logger_test_idempotent');
    log.info('once');

    expect(
      LoggerUtils.logs.where((r) => r.message == 'once'),
      hasLength(1),
    );
  });
}
