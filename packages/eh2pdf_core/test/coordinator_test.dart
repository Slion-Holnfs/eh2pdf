import 'dart:convert';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('ConvertTask JSON', () {
    test('round-trip 保留选项/状态/进度', () {
      final t = ConvertTask(
        id: 'x1',
        url: 'https://e-hentai.org/g/123456/abcdef1234/',
        options: const ConvertOptions(
            mode: 'archive', source: 'aah', cbz: true, requireConfirm: false),
      );
      t.state = TaskState.running;
      t.stage = 'downloading';
      t.pageDone = 3;
      t.pageTotal = 10;
      final j = jsonDecode(jsonEncode(t.toJson())) as Map<String, dynamic>;
      final r = ConvertTask.fromJson(j);
      expect(r.options.mode, 'archive');
      expect(r.options.cbz, isTrue);
      expect(r.state, TaskState.running);
      expect(r.progress, 0.3);
      expect(r.parsed?.gid, 123456);
      expect(r.url, t.url);
      final q = ConvertTask.fromJson(j, resetActive: true);
      expect(q.state, TaskState.queued);
    });

    test('事件 JSON 可跨 isolate 序列化', () {
      final e = CoordinatorEvent('preview', taskId: 't1', data: {'a': 1});
      final j = jsonDecode(jsonEncode(e.toJson())) as Map<String, dynamic>;
      final r = CoordinatorEvent.fromJson(j);
      expect(r.type, 'preview');
      expect(r.taskId, 't1');
      expect(r.data?['a'], 1);
    });
  });

  group('Coordinator', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('eh2pdf_jobs');
    });

    tearDown(() async {
      await tmp.delete(recursive: true);
    });

    test('非法 URL 直接失败并广播 failed 事件', () async {
      final c = Coordinator(persistJobs: false, jobsDir: tmp.path);
      final events = <CoordinatorEvent>[];
      c.events.listen(events.add);
      final t = c.submit('not a url', const ConvertOptions(requireConfirm: false));
      await pumpEventQueue();
      expect(t.state, TaskState.failed);
      expect(t.error, contains('无法识别的 URL'));
      expect(events.any((e) => e.type == 'failed'), isTrue);
      await c.dispose();
    });

    test('有效 URL 但无账号 → failed 并提示账号错误', () async {
      final c = Coordinator(
          config: const Config(), persistJobs: false, jobsDir: tmp.path);
      final t = c.submit('https://e-hentai.org/g/123456/abcdef1234/',
          const ConvertOptions(requireConfirm: false));
      for (var i = 0; i < 100 && t.state != TaskState.failed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(t.state, TaskState.failed);
      expect(t.error, contains('没有可用于'));
      await c.dispose();
    });

    test('jobs.json 恢复:running/queued → 重新排队,done 保留', () async {
      final tasks = [
        {
          'id': 'r1',
          'url': 'https://e-hentai.org/g/111111/aaaaaaaaaa/',
          'options': const ConvertOptions(requireConfirm: false).toJson(),
          'state': 'running',
          'stage': 'downloading',
          'page_done': 1,
          'page_total': 10,
        },
        {
          'id': 'q1',
          'url': 'https://e-hentai.org/g/222222/bbbbbbbbbb/',
          'options': const ConvertOptions(requireConfirm: false).toJson(),
          'state': 'queued',
        },
        {
          'id': 'd1',
          'url': 'https://e-hentai.org/g/333333/cccccccccc/',
          'options': const ConvertOptions(requireConfirm: false).toJson(),
          'state': 'done',
          'stage': 'done',
        },
      ];
      File(p.join(tmp.path, 'jobs.json'))
          .writeAsStringSync(jsonEncode({'tasks': tasks}));

      final c = Coordinator(
          config: const Config(),
          maxConcurrency: 1,
          persistJobs: true,
          jobsDir: tmp.path);
      expect(c.tasks.length, 3);
      final q = c.taskById('q1')!;
      final d = c.taskById('d1')!;
      // 同步取消:q1 尚在队列(maxConcurrency=1,r1 先占槽)
      expect(c.cancel('q1'), isTrue);
      expect(q.state, TaskState.cancelled);
      expect(d.state, TaskState.done);
      await c.dispose();

      // 持久化文件里 q1 已为 cancelled
      final saved = jsonDecode(File(p.join(tmp.path, 'jobs.json'))
          .readAsStringSync()) as Map<String, dynamic>;
      final qs = (saved['tasks'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((m) => m['id'] == 'q1');
      expect(qs['state'], 'cancelled');
    });

    test('损坏的 jobs.json 不致命', () async {
      File(p.join(tmp.path, 'jobs.json')).writeAsStringSync('{broken');
      final c = Coordinator(persistJobs: true, jobsDir: tmp.path);
      expect(c.tasks, isEmpty);
      await c.dispose();
    });
  });
}
