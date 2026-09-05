import 'package:eh2pdf_app/ui/home_page.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter_test/flutter_test.dart';

ConvertTask _task(TaskState state) {
  final task = ConvertTask(
    id: state.name,
    url: 'https://e-hentai.org/g/1/aaaaaaaaaa/',
    options: const ConvertOptions(),
  );
  task.state = state;
  return task;
}

void main() {
  test('已完成任务不显示批量取消操作', () {
    expect(selectionHasCancellableTasks([_task(TaskState.done)]), isFalse);
    expect(selectionHasCancellableTasks([_task(TaskState.failed)]), isFalse);
    expect(selectionHasCancellableTasks([_task(TaskState.cancelled)]), isFalse);
  });

  test('活动或暂停任务可以批量取消', () {
    expect(selectionHasCancellableTasks([_task(TaskState.running)]), isTrue);
    expect(selectionHasCancellableTasks([_task(TaskState.paused)]), isTrue);
  });
}
