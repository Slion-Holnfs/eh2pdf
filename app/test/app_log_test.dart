import 'package:eh2pdf_app/services/app_log.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('日志等级过滤低优先级消息', () {
    final log = AppLog.instance;
    final before = log.entries.length;
    log.setMinimumLevel('warning');
    log.debug('hidden debug');
    log.info('hidden info');
    expect(log.entries.length, before);
    log.warning('visible warning');
    expect(log.entries.length, before + 1);
    log.setMinimumLevel('info');
  });
}
