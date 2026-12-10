import 'vault_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class _MetadataPauseAdapter implements HttpClientAdapter {
  _MetadataPauseAdapter({
    this.pauseOn = 'gdata',
    this.onHeld,
    this.gdataFilesize = 102400,
    this.gdataPosted = '1700000000',
    this.galleryHtml =
        '<html><div id="gd1"><img src="https://ehgt.org/t/01/02/cover.jpg"/></div></html>',
  });

  final String pauseOn;
  final void Function()? onHeld;
  final Object? gdataFilesize;
  final Object? gdataPosted;
  final String galleryHtml;

  int gdataCalls = 0;
  int galleryHtmlCalls = 0;
  int myTagsCalls = 0;
  bool _heldOnce = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final uri = options.uri;
    if (uri.path == '/api.php') {
      gdataCalls++;
      if (pauseOn == 'gdata' && !_heldOnce) {
        _heldOnce = true;
        onHeld?.call();
        final gate = Completer<void>();
        cancelFuture?.then((_) {
          if (!gate.isCompleted) gate.complete();
        });
        await gate.future;
        throw DioException.requestCancelled(
          requestOptions: options,
          reason: 'paused',
        );
      }
      return ResponseBody.fromString(
        jsonEncode({
          'gmetadata': [
            {
              'gid': 123456,
              'token': 'abcdef1234',
              'title': 'Sample Gallery',
              'title_jpn': 'サンプル画廊',
              'category': 'Doujinshi',
              'thumb': 'https://ehgt.org/t/01/02/sample.jpg',
              'uploader': 'tester',
              'posted': gdataPosted,
              'filecount': '12',
              'filesize': gdataFilesize,
              'rating': '4.50',
              'tags': ['artist:demo', 'language:chinese'],
            }
          ]
        }),
        200,
      );
    }
    if (uri.path.startsWith('/g/')) {
      galleryHtmlCalls++;
      if (pauseOn == 'cover' && !_heldOnce) {
        _heldOnce = true;
        onHeld?.call();
        final gate = Completer<void>();
        cancelFuture?.then((_) {
          if (!gate.isCompleted) gate.complete();
        });
        await gate.future;
        throw DioException.requestCancelled(
          requestOptions: options,
          reason: 'paused',
        );
      }
      return ResponseBody.fromString(
        galleryHtml,
        200,
      );
    }
    if (uri.path == '/mytags') {
      myTagsCalls++;
      if (pauseOn == 'mytags' && !_heldOnce) {
        _heldOnce = true;
        onHeld?.call();
        final gate = Completer<void>();
        cancelFuture?.then((_) {
          if (!gate.isCompleted) gate.complete();
        });
        await gate.future;
        throw DioException.requestCancelled(
          requestOptions: options,
          reason: 'paused',
        );
      }
      return ResponseBody.fromString(
        '''
        <html><body>
          <input type="checkbox" id="tagset_enable" checked="checked"/>
          <input type="text" id="tagcolor" value="#123456"/>
          <div id="usertags_outer">
            <div id="usertag_1">
              <div id="tagpreview_1" class="gt" title="artist:demo"></div>
              <input type="checkbox" id="tagwatch_1" checked="checked"/>
              <input type="text" id="tagcolor_1" value="#abcdef"/>
            </div>
          </div>
        </body></html>
        ''',
        200,
      );
    }
    return ResponseBody.fromString('', 404);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  useTestVault();
  test('gallery queue persists selected tags and merges them with fresh gallery data', () {
    const selection = BookMetadata(
      tags: ['artist:Smith', 'category:Maps'],
      tagNames: {'category:Maps': '地图'},
      japaneseTitle: '図録☆',
      pageCount: 2,
    );
    final options = const ConvertOptions().forGalleryProfile('sample', book: selection);
    final restored = ConvertOptions.fromJson(jsonDecode(jsonEncode(options.toJson())));
    const fetched = GalleryMeta(gid: 12, token: '1234567890', site: EhSite.ehentai,
      title: 'Atlas', rating: 4, filecount: 3, tags: ['artist:Smith', 'other:survey']);
    final meta = restored.galleryBook!.mergeIntoGallery(fetched).withDisplayTitle(true);
    expect(meta.tags, ['artist:Smith', 'other:survey', 'category:Maps']);
    expect(meta.tagNames['category:Maps'], '地图');
    expect([meta.title, meta.filecount, meta.rating, meta.gid], ['図録☆', 3, 4.0, 12]);
    expect(options.forGalleryProfile('next').galleryBook, isNull);
    expect(ConvertOptions.fromJson({}).galleryBook, isNull);
  });
  test('搜索结果标题使用 gdata 日语原题，缺失时保留列表标题', () {
    const entries = [
      GalleryEntry(
        gid: 1,
        token: 'aaaaaaaaaa',
        site: EhSite.ehentai,
        title: 'Translated title',
      ),
      GalleryEntry(
        gid: 2,
        token: 'bbbbbbbbbb',
        site: EhSite.ehentai,
        title: 'Fallback title',
      ),
    ];
    const meta = GalleryMeta(
      gid: 1,
      token: 'aaaaaaaaaa',
      site: EhSite.ehentai,
      title: 'Romanized title',
      titleJpn: '日本語タイトル',
    );
    final result = applyJapaneseSearchTitles(entries, {1: meta});
    expect(result.map((e) => e.title), ['日本語タイトル', 'Fallback title']);
  });

  test('批量入队合并同一画廊，保留顺序和无效链接的独立结果', () async {
    final dir = await Directory.systemTemp.createTemp('eh2pdf_batch_');
    addTearDown(() => dir.delete(recursive: true));
    final core = Coordinator(config: const Config(), jobsDir: dir.path);
    final submitted = core.submitBatch([
      'https://e-hentai.org/g/1/aaaaaaaaaa/',
      'invalid',
      'https://exhentai.org/g/1/aaaaaaaaaa/',
    ], const ConvertOptions());
    expect(submitted[0], same(submitted[2]));
    expect(submitted[1].state, TaskState.failed);
    final saved = CredentialVault.readJson(
        File(p.join(dir.path, 'jobs.json')), 'jobs')['tasks'] as List;
    expect(saved.map((row) => row['id']), [submitted[0].id, submitted[1].id]);
    await pumpEventQueue();
    await core.dispose();
  });
  test('bulk pause saves the final queue in FIFO order and clears the ID index', () async {
    final dir = Directory(Config.dirOverride!);
    final c = Coordinator(config: const Config(), jobsDir: dir.path);
    addTearDown(c.dispose);
    final jobs = c.submitBatch(List.generate(12, (i) => 'invalid-$i'), const ConvertOptions());
    for (final job in jobs) {
      job.state = TaskState.awaitingConfirm;
      job.stage = 'review_pages';
    }
    expect(c.pauseAll(), jobs.length);
    final rows = CredentialVault.readJson(File(p.join(dir.path, 'jobs.json')), 'jobs')['tasks'] as List;
    expect(rows.map((r) => r['state']), everyElement('paused'));
    expect(rows.map((r) => r['id']), jobs.map((t) => t.id));
    expect(c.removeTask(jobs[3].id), isTrue);
    expect(c.taskById(jobs[3].id), isNull);
    expect(c.taskById(jobs[4].id), same(jobs[4]));
    expect(c.clearAll(), 0);
    expect(c.tasks, isEmpty);
    expect(c.taskById(jobs[4].id), isNull);
  });
  group('ConvertTask JSON', () {
    test('image compression is captured when a gallery is queued', () {
      expect(const ConvertOptions(compressImages: true).quality, 80);
      expect(ConvertOptions.fromJson(const {'compress_images': true}).quality, 80);
      expect(ConvertOptions.fromJson(const {'quality': 'invalid'}).quality, 95);
      const options = ConvertOptions(compressImages: true, quality: 32);
      final task = ConvertTask(
        id: 'queued',
        url: 'https://example.org/book',
        options: options.forGalleryProfile('sample'),
      );
      final json = jsonDecode(jsonEncode(task.toJson())) as Map<String, dynamic>;
      final restored = ConvertTask.fromJson(json).options;
      expect(restored.compressImages, isTrue);
      expect(restored.quality, 32);
      final legacy = ConvertOptions.fromJson(const {'quality': 91});
      expect(legacy.compressImages, isFalse);
      expect(legacy.quality, 91);
    });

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
      t.retryCount = 2;
      final j = jsonDecode(jsonEncode(t.toJson())) as Map<String, dynamic>;
      final r = ConvertTask.fromJson(j);
      expect(r.options.mode, 'archive');
      expect(r.options.cbz, isTrue);
      expect(r.state, TaskState.running);
      expect(r.progress, 0.3);
      expect(r.parsed?.gid, 123456);
      expect(r.url, t.url);
      expect(r.retryCount, 2);
      final q = ConvertTask.fromJson(j, resetActive: true);
      expect(q.state, TaskState.queued);
    });

    test('confirmed 标志与日语标题持久化(暂停/恢复不二次确认的依据)', () {
      final t = ConvertTask(
        id: 'x2',
        url: 'https://e-hentai.org/g/123456/abcdef1234/',
        options: const ConvertOptions(requireConfirm: true),
      );
      t.confirmed = true;
      t.meta = const GalleryMeta(
        gid: 123456,
        token: 'abcdef1234',
        site: EhSite.ehentai,
        title: 'Romanized Title',
        titleJpn: '日本語タイトル',
      );
      final j = jsonDecode(jsonEncode(t.toJson())) as Map<String, dynamic>;
      expect(j['confirmed'], isTrue);
      expect(j['title_jpn'], '日本語タイトル');
      final r = ConvertTask.fromJson(j);
      expect(r.confirmed, isTrue);
      expect(r.meta?.title, 'Romanized Title');
      expect(r.meta?.titleJpn, '日本語タイトル');
      // 缺省时 confirmed=false(旧 jobs.json 兼容)
      final legacy = ConvertTask.fromJson({
        'id': 'x3',
        'url': 'https://e-hentai.org/g/1/aaaaaaaaaa/',
        'options': const ConvertOptions().toJson(),
        'state': 'paused',
      });
      expect(legacy.confirmed, isFalse);
    });

    test('ConvertOptions 默认直下图廊且历史 auto 配置安全归一化', () {
      const o = ConvertOptions();
      expect(o.mode, 'direct');
      expect(o.source, 'aah');
      expect(o.requireConfirm, isTrue);
      expect(ConvertOptions.fromJson(const {}).mode, 'direct');
      expect(ConvertOptions.fromJson(const {}).source, 'aah');
      final legacy = ConvertOptions.fromJson(const {
        'mode': 'auto',
        'source': 'auto',
        'image_size': 'original',
      });
      expect(legacy.mode, 'direct');
      expect(legacy.source, 'aah');
      expect(legacy.imageSize, 'resample');
      final explicit = ConvertOptions.fromJson(const {
        'mode': 'archive',
        'source': 'official',
        'image_size': 'original',
      });
      expect(explicit.mode, 'archive');
      expect(explicit.source, 'official');
      expect(explicit.imageSize, 'original');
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
      final t =
          c.submit('not a url', const ConvertOptions(requireConfirm: false));
      await pumpEventQueue();
      expect(t.state, TaskState.failed);
      expect(t.error, contains('无法识别的 URL'));
      expect(events.any((e) => e.type == 'failed'), isTrue);
      await c.dispose();
    });

    test('有效 URL 但无账号 → failed 并提示账号错误', () async {
      final c = Coordinator(
          config: const Config(), persistJobs: false, jobsDir: tmp.path);
      final terminal = c.events.firstWhere((event) => event.type == 'failed');
      final t = c.submit('https://e-hentai.org/g/123456/abcdef1234/',
          const ConvertOptions(requireConfirm: false));
      for (var i = 0; i < 100 && t.state != TaskState.failed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(t.state, TaskState.failed);
      expect(t.error, contains('没有可用于'));
      final failure = await terminal;
      expect(failure.taskId, t.id);
      expect(failure.data!['stage'], isNot('failed'));
      expect(failure.data!['stack'], contains('coordinator.dart'));
      expect(failure.data!['reason'], contains('没有可用于'));
      await c.dispose();
    });

    test('同一活动图廊重复提交会复用既有任务', () async {
      final c = Coordinator(
          config: const Config(), persistJobs: false, jobsDir: tmp.path);
      const url = 'https://e-hentai.org/g/123456/abcdef1234/';
      final first = c.submit(url, const ConvertOptions(requireConfirm: false));
      final second = c.submit(url, const ConvertOptions(requireConfirm: false));
      expect(identical(second, first), isTrue);
      expect(c.tasks, hasLength(1));
      await c.dispose();
    });

    test('跨站同 gid 共用缓存，重试不能和已暂停任务争用目录', () async {
      final records = [
        {
          'id': 'old',
          'state': 'failed',
          'url': 'https://exhentai.org/g/123456/abcdef1234/'
        },
        {
          'id': 'current',
          'state': 'paused',
          'url': 'https://e-hentai.org/g/123456/abcdef1234/'
        },
      ];
      File(p.join(tmp.path, 'jobs.json'))
          .writeAsStringSync(jsonEncode({'tasks': records}));
      final c = Coordinator(
          config: const Config(), persistJobs: false, jobsDir: tmp.path);
      addTearDown(c.dispose);
      expect(c.retryTask('old'), isFalse);
      expect(c.submit(records.first['url']!, const ConvertOptions()).id,
          'current');
    });

    test('超过 500 项的历史与单行损坏均不丢失后续任务', () async {
      final records = [
        for (var i = 0; i < 501; i++)
          {
            'id': '$i',
            'state': 'done',
            'url': 'https://e-hentai.org/g/123456/abcdef1234/'
          },
        {'id': false},
        {
          'id': 'latest',
          'state': 'paused',
          'url': 'https://e-hentai.org/g/123456/abcdef1234/'
        },
      ];
      File(p.join(tmp.path, 'jobs.json'))
          .writeAsStringSync(jsonEncode({'tasks': records}));
      final c = Coordinator(
          config: const Config(), persistJobs: false, jobsDir: tmp.path);
      addTearDown(c.dispose);
      expect(c.tasks.length, 502);
      expect(c.taskById('latest')!.state, TaskState.paused);
    });

    test('恢复时会合并同一图廊的活动重复任务', () async {
      final jobs = [
        for (final id in ['first', 'duplicate'])
          {
            'id': id,
            'url': 'https://e-hentai.org/g/123456/abcdef1234/',
            'options': const ConvertOptions(requireConfirm: false).toJson(),
            'state': 'queued',
          },
      ];
      File(p.join(tmp.path, 'jobs.json'))
          .writeAsStringSync(jsonEncode({'tasks': jobs}));
      final c = Coordinator(
          config: const Config(), persistJobs: false, jobsDir: tmp.path);
      expect(c.tasks, hasLength(1));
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
      final saved =
          CredentialVault.readJson(File(p.join(tmp.path, 'jobs.json')), 'jobs')
              as Map<String, dynamic>;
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

    test('removeTask:排队任务立即移除并持久化,广播 removed', () async {
      File(p.join(tmp.path, 'jobs.json')).writeAsStringSync(jsonEncode({
        'tasks': [
          {
            'id': 'r1',
            'url': 'https://e-hentai.org/g/111111/aaaaaaaaaa/',
            'options': const ConvertOptions(requireConfirm: false).toJson(),
            'state': 'queued',
          },
          {
            'id': 'r2',
            'url': 'https://e-hentai.org/g/222222/bbbbbbbbbb/',
            'options': const ConvertOptions(requireConfirm: false).toJson(),
            'state': 'queued',
          },
        ],
      }));
      final c = Coordinator(
          config: const Config(),
          maxConcurrency: 1,
          persistJobs: true,
          jobsDir: tmp.path);
      final removed = <String>[];
      c.events.listen((e) {
        if (e.type == 'removed') removed.add(e.taskId!);
      });
      // r1 先占槽进入 running,r2 保持排队 → 应被立即移除
      expect(c.removeTask('r2'), isTrue);
      expect(c.taskById('r2'), isNull);
      await pumpEventQueue();
      expect(removed, ['r2']);
      final saved =
          CredentialVault.readJson(File(p.join(tmp.path, 'jobs.json')), 'jobs')
              as Map<String, dynamic>;
      final ids = (saved['tasks'] as List)
          .cast<Map<String, dynamic>>()
          .map((m) => m['id'])
          .toList();
      expect(ids, isNot(contains('r2')));
      expect(c.removeTask('nope'), isFalse);
      await c.dispose();
    });

    test('pause/resume:排队任务暂停后不被拉起,继续后重新排队', () async {
      File(p.join(tmp.path, 'jobs.json')).writeAsStringSync(jsonEncode({
        'tasks': [
          {
            'id': 'r1',
            'url': 'https://e-hentai.org/g/111111/aaaaaaaaaa/',
            'options': const ConvertOptions(requireConfirm: false).toJson(),
            'state': 'queued',
          },
          {
            'id': 'r2',
            'url': 'https://e-hentai.org/g/222222/bbbbbbbbbb/',
            'options': const ConvertOptions(requireConfirm: false).toJson(),
            'state': 'queued',
          },
        ],
      }));
      final c = Coordinator(
          config: const Config(),
          maxConcurrency: 1,
          persistJobs: true,
          jobsDir: tmp.path);
      // r1 先占槽进入 running,r2 排队 → 暂停 r2
      expect(c.pause('r2'), isTrue);
      expect(c.taskById('r2')!.state, TaskState.paused);
      // 等 r1 失败释放槽位后,r2 仍保持 paused(不被 pump 拉起)
      for (var i = 0;
          i < 100 && c.taskById('r1')!.state == TaskState.running;
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(c.taskById('r2')!.state, TaskState.paused);
      // 持久化:r2 为 paused
      final saved =
          CredentialVault.readJson(File(p.join(tmp.path, 'jobs.json')), 'jobs')
              as Map<String, dynamic>;
      final r2 = (saved['tasks'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((m) => m['id'] == 'r2');
      expect(r2['state'], 'paused');
      // 继续 → 重新排队(槽位空余时会被立即拉起)
      expect(c.resume('r2'), isTrue);
      expect(
          c.taskById('r2')!.state, anyOf(TaskState.queued, TaskState.running));
      expect(c.resume('nope'), isFalse);
      await c.dispose();
    });

    test('pauseAll/resumeAll:批量暂停与继续', () async {
      File(p.join(tmp.path, 'jobs.json')).writeAsStringSync(jsonEncode({
        'tasks': [
          {
            'id': 'p1',
            'url': 'https://e-hentai.org/g/111111/aaaaaaaaaa/',
            'options': const ConvertOptions(requireConfirm: false).toJson(),
            'state': 'paused',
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
          },
        ],
      }));
      final c = Coordinator(
          config: const Config(),
          maxConcurrency: 1,
          persistJobs: true,
          jobsDir: tmp.path);
      // 恢复后 q1 被拉起(running);p1 保持 paused
      expect(c.resumeAll(), 1);
      expect(c.taskById('p1')!.state, TaskState.queued);
      // q1(running)+ p1(queued)均暂停;q1 在阶段边界生效
      expect(c.pauseAll(), 2);
      expect(c.taskById('p1')!.state, TaskState.paused);
      for (var i = 0;
          i < 100 && c.taskById('q1')!.state == TaskState.running;
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(c.taskById('q1')!.state, TaskState.paused);
      expect(c.taskById('d1')!.state, TaskState.done);
      await c.dispose();
    });

    test('paused 任务可取消/删除,clearAll 立即移除 paused', () async {
      File(p.join(tmp.path, 'jobs.json')).writeAsStringSync(jsonEncode({
        'tasks': [
          {
            'id': 'p1',
            'url': 'https://e-hentai.org/g/111111/aaaaaaaaaa/',
            'options': const ConvertOptions(requireConfirm: false).toJson(),
            'state': 'paused',
          },
          {
            'id': 'd1',
            'url': 'https://e-hentai.org/g/333333/cccccccccc/',
            'options': const ConvertOptions(requireConfirm: false).toJson(),
            'state': 'done',
          },
        ],
      }));
      final c = Coordinator(
          config: const Config(),
          maxConcurrency: 1,
          persistJobs: true,
          jobsDir: tmp.path);
      expect(c.cancel('p1'), isTrue);
      expect(c.taskById('p1')!.state, TaskState.cancelled);
      expect(c.removeTask('p1'), isTrue);
      expect(c.taskById('p1'), isNull);
      await c.dispose();
    });

    test('removeTask(deleteFiles):可选同时删除缓存目录与 PDF/CBZ 产物', () async {
      final oldOverride = Config.dirOverride;
      Config.dirOverride = tmp.path;
      try {
        final cacheDir =
            Directory(p.join(Config.dataDirPath, 'cache', '123456'));
        await cacheDir.create(recursive: true);
        final cacheFile = File(p.join(cacheDir.path, '001.jpg'));
        await cacheFile.writeAsString('img');
        final pdf = File(p.join(tmp.path, 'out.pdf'));
        await pdf.writeAsString('pdf');
        final jobs = [
          {
            'id': 't1',
            'url': 'https://e-hentai.org/g/123456/abcdef1234/',
            'options': const ConvertOptions(requireConfirm: false).toJson(),
            'state': 'done',
            'output_path': pdf.path,
          },
          {
            'id': 't2',
            'url': 'https://e-hentai.org/g/123456/abcdef1234/',
            'options': const ConvertOptions(requireConfirm: false).toJson(),
            'state': 'done',
          },
          {
            'id': 't3',
            'url': 'https://e-hentai.org/g/123456/abcdef1234/',
            'options': const ConvertOptions(requireConfirm: false).toJson(),
            'state': 'done',
            'output_path': pdf.path,
          },
        ];
        File(p.join(tmp.path, 'jobs.json'))
            .writeAsStringSync(jsonEncode({'tasks': jobs}));
        final c = Coordinator(
            config: const Config(),
            maxConcurrency: 1,
            persistJobs: true,
            jobsDir: tmp.path);
        // deleteFiles:true → 缓存目录与 PDF 产物一并删除
        expect(c.removeTask('t1', deleteFiles: true), isTrue);
        for (var i = 0;
            i < 20 && (cacheDir.existsSync() || pdf.existsSync());
            i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(cacheDir.existsSync(), isFalse);
        expect(pdf.existsSync(), isFalse);
        // deleteFiles:false(默认)→ 只删队列记录,文件保留
        await cacheDir.create(recursive: true);
        await cacheFile.writeAsString('img');
        expect(c.removeTask('t2'), isTrue);
        await pumpEventQueue();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(cacheDir.existsSync(), isTrue);
        await pdf.writeAsString('export to keep');
        expect(c.removeTask('t3', deleteCache: true), isTrue);
        for (var i = 0; i < 20 && cacheFile.existsSync(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(cacheFile.existsSync(), isFalse);
        expect(await pdf.readAsString(), 'export to keep');
        await c.dispose();
      } finally {
        Config.dirOverride = oldOverride;
      }
    });

    test('clearFinished 仅移除终态任务', () async {
      File(p.join(tmp.path, 'jobs.json')).writeAsStringSync(jsonEncode({
        'tasks': [
          for (final (i, s) in [
            ('a', 'done'),
            ('b', 'failed'),
            ('c', 'cancelled'),
            ('d', 'queued')
          ].indexed)
            {
              'id': s.$1,
              'url': 'https://e-hentai.org/g/1$i/abcdef1234/',
              'options': const ConvertOptions(requireConfirm: false).toJson(),
              'state': s.$2,
            },
        ],
      }));
      final c = Coordinator(
          config: const Config(),
          maxConcurrency: 1,
          persistJobs: true,
          jobsDir: tmp.path);
      expect(c.clearFinished(), 3);
      expect(c.taskById('d'), isNotNull);
      expect(c.taskById('a'), isNull);
      await c.dispose();
    });

    test('clearFinished only deletes exports covered by the confirmation',
        () async {
      final c = Coordinator(config: const Config(), jobsDir: tmp.path);
      addTearDown(c.dispose);
      final first = c.submit('fixture-a', const ConvertOptions());
      final second = c.submit('fixture-b', const ConvertOptions());
      final retried = c.submit('fixture-c', const ConvertOptions());
      first.state = TaskState.done;
      second.state = TaskState.running;
      final firstPdf = File(p.join(tmp.path, 'first.pdf'))
        ..writeAsStringSync('first');
      final secondPdf = File(p.join(tmp.path, 'newly-finished.pdf'))
        ..writeAsStringSync('second');
      first.outputPath = firstPdf.path;
      second.outputPath = secondPdf.path;
      final confirmed = {
        for (final task in c.tasks)
          if (task.state == TaskState.done || task.state == TaskState.failed)
            task.id: task.state,
      };
      second.state = TaskState.done;
      retried.state = TaskState.done;

      expect(() => c.clearFinished(deleteFiles: true), throwsArgumentError);
      expect(c.clearFinished(confirmedTasks: confirmed, deleteFiles: true), 1);
      for (var i = 0; i < 100 && firstPdf.existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(firstPdf.existsSync(), isFalse);
      expect(await secondPdf.readAsString(), 'second');
      expect(c.tasks, [second, retried]);
    });

    test('clearFinished preserves an export referenced by a retained task',
        () async {
      final c = Coordinator(config: const Config(), jobsDir: tmp.path);
      addTearDown(c.dispose);
      final removed = c.submit('fixture-a', const ConvertOptions())
        ..state = TaskState.done;
      final retained = c.submit('fixture-b', const ConvertOptions())
        ..state = TaskState.done;
      final shared = File(p.join(tmp.path, 'shared.pdf'))
        ..writeAsStringSync('latest PDF');
      final cbz = File(p.join(tmp.path, 'old.cbz'))..writeAsStringSync('old CBZ');
      removed.outputPath = retained.outputPath = shared.path;
      removed.cbzPath = cbz.path;
      expect(
          c.clearFinished(
            confirmedTasks: {removed.id: TaskState.done},
            deleteFiles: true,
          ),
          1);
      for (var i = 0; i < 100 && cbz.existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(cbz.existsSync(), isFalse);
      expect(await shared.readAsString(), 'latest PDF');
    });

    test('失败任务可重新入队并保留重试次数', () async {
      File(p.join(tmp.path, 'jobs.json')).writeAsStringSync(jsonEncode({
        'tasks': [
          {
            'id': 'retry-me',
            'url': 'https://e-hentai.org/g/123456/abcdef1234/',
            'options': const ConvertOptions(requireConfirm: false).toJson(),
            'state': 'failed',
            'retry_count': 1,
          },
        ],
      }));
      final c = Coordinator(
        config: const Config(),
        maxConcurrency: 1,
        persistJobs: true,
        jobsDir: tmp.path,
      );
      expect(c.retryTask('retry-me'), isTrue);
      expect(c.taskById('retry-me')?.retryCount, 2);
      expect(c.retryTask('missing'), isFalse);
      await c.dispose();
    });

    test('clearAll 清空队列并取消运行中任务', () async {
      File(p.join(tmp.path, 'jobs.json')).writeAsStringSync(jsonEncode({
        'tasks': [
          {
            'id': 'a',
            'url': 'https://e-hentai.org/g/100000/abcdef1234/',
            'options': const ConvertOptions(requireConfirm: false).toJson(),
            'state': 'queued',
          },
          {
            'id': 'b',
            'url': 'https://e-hentai.org/g/200000/abcdef1234/',
            'options': const ConvertOptions(requireConfirm: false).toJson(),
            'state': 'done',
          },
        ],
      }));
      final c = Coordinator(
          config: const Config(),
          maxConcurrency: 1,
          persistJobs: true,
          jobsDir: tmp.path);
      // 构造时 'a' 可能已被 pump 拉起进入 running → 该任务在阶段边界排空
      final draining = c.clearAll();
      expect(draining, lessThanOrEqualTo(1));
      for (var i = 0; i < 100 && c.tasks.isNotEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(c.tasks, isEmpty);
      await c.dispose();
    });

    test('worker 入口:dir_override 注入配置目录(Android 账号丢失 bug 回归)', () async {
      final base = await Directory.systemTemp.createTemp('eh2pdf_worker');
      addTearDown(() => base.delete(recursive: true));
      final rp = ReceivePort();
      final messages = rp.asBroadcastStream();
      addTearDown(rp.close);
      await Isolate.spawn(coordinatorWorkerEntry, [
        rp.sendPort,
        {'dir_override': base.path},
      ]);
      final ready = await messages
          .firstWhere((m) => m is Map && m['type'] == 'ready',
              orElse: () => null)
          .timeout(const Duration(seconds: 10));
      expect(ready, isNotNull);
      final m = ready as Map;
      expect(m['config_dir'], p.join(base.path, 'config'));
      final commands = m['port'] as SendPort;
      final errored =
          messages.firstWhere((e) => e is Map && e['type'] == 'error');
      commands.send({'cmd': 'submit_folder', 'folder': 5});
      final event = await errored.timeout(const Duration(seconds: 3)) as Map;
      expect(event['operation'], 'tasks/submit_folder');
      expect(event['stack'], contains('coordinator.dart'));
      final reply = ReceivePort();
      addTearDown(reply.close);
      commands.send({
        'cmd': 'page_order',
        'task_id': 'missing',
        'order': <int>[],
        'reply': reply.sendPort
      });
      expect(await reply.first.timeout(const Duration(seconds: 3)), false);
      commands.send({'cmd': 'shutdown'});
    });

    test('galleryProfileId 任务删除缓存后同步清理空的 venera/<taskId> 外壳目录', () async {
      final oldOverride = Config.dirOverride;
      Config.dirOverride = tmp.path;
      try {
        const taskId = '1700000000000-7';
        final outer =
            Directory(p.join(Config.dataDirPath, 'cache', 'venera', taskId));
        final gallery = Directory(p.join(outer.path, '123456'))
          ..createSync(recursive: true);
        File(p.join(gallery.path, '001.jpg')).writeAsStringSync('img');
        File(p.join(tmp.path, 'jobs.json')).writeAsStringSync(jsonEncode({
          'tasks': [
            {
              'id': taskId,
              'url': 'https://e-hentai.org/g/123456/abcdef1234/',
              'options': const ConvertOptions(requireConfirm: false)
                  .forGalleryProfile('profile-1')
                  .toJson(),
              'state': 'done',
            },
          ],
        }));
        final c = Coordinator(
          config: const Config(),
          maxConcurrency: 1,
          persistJobs: true,
          jobsDir: tmp.path,
        );
        addTearDown(c.dispose);
        expect(c.removeTask(taskId, deleteCache: true), isTrue);
        for (var i = 0; i < 30 && outer.existsSync(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        expect(gallery.existsSync(), isFalse);
        expect(outer.existsSync(), isFalse);
      } finally {
        Config.dirOverride = oldOverride;
      }
    });

    test('解析元数据阶段暂停后再继续，可正常完成解析且不残留“已暂停”文案', () async {
      final oldOverride = Config.dirOverride;
      Config.dirOverride = tmp.path;
      try {
        // 预先写入本地标签库缓存（tagdb.json），避免 _tagDb() 触发真实网络请求
        await const TagDb(
          namespaces: {'artist': '作者'},
          tags: {'artist:demo': '示例'},
          version: 'test',
        ).save(Config.dataDirPath);

        final held = Completer<void>();
        final adapter = _MetadataPauseAdapter(
          pauseOn: 'gdata',
          onHeld: () {
            if (!held.isCompleted) held.complete();
          },
        );
        const testAccount = Account(
          id: 'acc-1',
          name: 'test',
          ipbMemberId: '1',
          ipbPassHash: 'hash',
          throttleSeconds: 0,
        );
        final c = Coordinator(
          config: const Config(accounts: [testAccount]),
          maxConcurrency: 1,
          persistJobs: false,
          jobsDir: tmp.path,
          ehClientFactory: (_, session, limiter, cancelToken) => EhClient(
            session: session,
            limiter: limiter,
            cancelToken: cancelToken,
            retryAttempts: 1,
            dio: Dio()..httpClientAdapter = adapter,
          ),
        );
        addTearDown(c.dispose);

        final progressAfterResume = <String?>[];
        var resumed = false;
        final previewReady = Completer<CoordinatorEvent>();
        final pausedReady = Completer<void>();
        final sub = c.events.listen((event) {
          final taskMap = event.data?['task'] as Map<String, dynamic>?;
          if (event.type == 'task' && taskMap != null) {
            if (taskMap['state'] == 'paused' && !pausedReady.isCompleted) {
              pausedReady.complete();
            }
            if (resumed && taskMap['state'] == 'running') {
              progressAfterResume.add(taskMap['progress_text'] as String?);
            }
          }
          if (event.type == 'preview' && !previewReady.isCompleted) {
            previewReady.complete(event);
          }
        });
        addTearDown(sub.cancel);

        final task = c.submit(
          'https://e-hentai.org/g/123456/abcdef1234/',
          const ConvertOptions(requireConfirm: true),
        );
        await held.future.timeout(const Duration(seconds: 5));
        expect(task.stage, 'parsing');
        expect(c.pause(task.id), isTrue);
        await pausedReady.future.timeout(const Duration(seconds: 5));
        expect(task.state, TaskState.paused);

        resumed = true;
        expect(c.resume(task.id), isTrue);
        expect(task.progressText, isNot('已暂停'));
        final previewEvent =
            await previewReady.future.timeout(const Duration(seconds: 5));
        expect(previewEvent.data?['preview']?['title'], 'サンプル画廊');
        expect(task.state, TaskState.awaitingConfirm);
        expect(task.stage, 'preview');
        expect(progressAfterResume, everyElement(isNot('已暂停')));
        expect(adapter.gdataCalls, 2);
      } finally {
        Config.dirOverride = oldOverride;
      }
    });

    test('在解析后半段（封面/MyTags）点击暂停会立即中止且不污染 MyTags 缓存，恢复后正常预览',
        () async {
      final oldOverride = Config.dirOverride;
      Config.dirOverride = tmp.path;
      try {
        await const TagDb(
          namespaces: {'artist': '作者'},
          tags: {'artist:demo': '示例'},
          version: 'test',
        ).save(Config.dataDirPath);

        final held = Completer<void>();
        final adapter = _MetadataPauseAdapter(
          pauseOn: 'mytags',
          onHeld: () {
            if (!held.isCompleted) held.complete();
          },
        );
        const testAccount = Account(
          id: 'acc-2',
          name: 'test2',
          ipbMemberId: '1',
          ipbPassHash: 'hash',
          throttleSeconds: 0,
        );
        final c = Coordinator(
          config: const Config(accounts: [testAccount]),
          maxConcurrency: 2,
          persistJobs: false,
          jobsDir: tmp.path,
          ehClientFactory: (_, session, limiter, cancelToken) => EhClient(
            session: session,
            limiter: limiter,
            cancelToken: cancelToken,
            retryAttempts: 1,
            dio: Dio()..httpClientAdapter = adapter,
          ),
        );
        addTearDown(c.dispose);

        final previewReady = Completer<CoordinatorEvent>();
        var autoResumed = false;
        final sub = c.events.listen((event) {
          final taskMap = event.data?['task'] as Map<String, dynamic>?;
          // 模拟收到 paused 事件时同步立刻恢复，验证不会双跑或破坏令牌/租约
          if (!autoResumed &&
              event.type == 'task' &&
              taskMap?['state'] == 'paused') {
            autoResumed = true;
            c.resume(event.taskId!);
          }
          if (event.type == 'preview' && !previewReady.isCompleted) {
            previewReady.complete(event);
          }
        });
        addTearDown(sub.cancel);

        final task = c.submit(
          'https://e-hentai.org/g/123456/abcdef1234/',
          const ConvertOptions(requireConfirm: true),
        );
        await held.future.timeout(const Duration(seconds: 5));
        expect(c.pause(task.id), isTrue);

        final previewEvent =
            await previewReady.future.timeout(const Duration(seconds: 5));
        expect(autoResumed, isTrue);
        expect(task.state, TaskState.awaitingConfirm);
        // 第一次 mytags 被取消不应写入 null 缓存，恢复后会重新请求并命中真实样式
        expect(adapter.myTagsCalls, 2);
        final tags = (previewEvent.data?['preview']?['tags'] as List?) ?? [];
        expect(tags, isNotEmpty);
        final artistTag = tags
            .cast<Map>()
            .firstWhere((tag) => tag['ns'] == 'artist' && tag['tag'] == 'demo');
        expect(artistTag['background'], '#abcdef');
      } finally {
        Config.dirOverride = oldOverride;
      }
    });

    test('图源任务在待确认预览态点击暂停立即进入 paused，恢复后可重新确认', () async {
      final c = Coordinator(
        config: const Config(),
        maxConcurrency: 1,
        persistJobs: false,
        jobsDir: tmp.path,
      );
      addTearDown(c.dispose);

      final task = c.submitSource(
        const SourceRequest(
          key: 'demo',
          sourceName: 'Demo',
          version: '1',
          scriptUrl: 'https://example.test/demo.js',
          profileId: 'default',
          comicId: 'c1',
          title: 'Demo Book',
        ),
        const ConvertOptions(requireConfirm: true),
      );
      for (var i = 0; i < 40 && task.state != TaskState.awaitingConfirm; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(task.state, TaskState.awaitingConfirm);
      expect(c.pause(task.id), isTrue);
      expect(task.state, TaskState.paused);
      expect(c.resume(task.id), isTrue);
      for (var i = 0; i < 40 && task.state != TaskState.awaitingConfirm; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(task.state, TaskState.awaitingConfirm);
    });

    test('画廊预览待确认态重复点击暂停或取消后立刻重试不会误取消任务', () async {
      final oldOverride = Config.dirOverride;
      Config.dirOverride = tmp.path;
      try {
        await const TagDb(
          namespaces: {'artist': '作者'},
          tags: {'artist:demo': '示例'},
          version: 'test',
        ).save(Config.dataDirPath);

        final adapter = _MetadataPauseAdapter(pauseOn: 'none');
        const testAccount = Account(
          id: 'venera:ehentai:default',
          name: 'profile-test',
          ipbMemberId: '1',
          ipbPassHash: 'hash',
          throttleSeconds: 0,
        );
        final c = Coordinator(
          config: const Config(),
          maxConcurrency: 1,
          persistJobs: false,
          jobsDir: tmp.path,
          galleryAccount: (_, _) => testAccount,
          ehClientFactory: (_, session, limiter, cancelToken) => EhClient(
            session: session,
            limiter: limiter,
            cancelToken: cancelToken,
            retryAttempts: 1,
            dio: Dio()..httpClientAdapter = adapter,
          ),
        );
        addTearDown(c.dispose);

        final task = c.submit(
          'https://e-hentai.org/g/123456/abcdef1234/',
          const ConvertOptions(
            requireConfirm: true,
            galleryProfileId: 'default',
          ),
        );
        for (var i = 0; i < 80 && task.state != TaskState.awaitingConfirm; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(task.state, TaskState.awaitingConfirm);

        // 连续两次暂停（模拟连点或 pauseAll）与紧随的 confirm 竞态都不应误取消任务
        expect(c.pause(task.id), isTrue);
        expect(c.pause(task.id), isTrue);
        expect(c.confirm(task.id), isFalse);
        for (var i = 0; i < 40 && task.state != TaskState.paused; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(task.state, TaskState.paused);

        // 恢复后应重新解析元数据并再次进入待确认，不闪现下载中阶段
        final runningStages = <String>[];
        final sub = c.events.listen((event) {
          final taskMap = event.data?['task'] as Map<String, dynamic>?;
          if (event.type == 'task' &&
              taskMap?['id'] == task.id &&
              taskMap?['state'] == 'running') {
            runningStages.add(taskMap?['stage'] as String? ?? '');
          }
        });
        addTearDown(sub.cancel);

        expect(c.resume(task.id), isTrue);
        for (var i = 0; i < 80 && task.state != TaskState.awaitingConfirm; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(task.state, TaskState.awaitingConfirm);
        expect(runningStages, isNotEmpty);
        expect(runningStages, everyElement('parsing'));

        // 待确认态取消后同步立刻重试，不应被旧 pending 回调误取消
        expect(c.cancel(task.id), isTrue);
        expect(task.state, TaskState.cancelled);
        expect(c.retryTask(task.id), isTrue);
        for (var i = 0; i < 80 && task.state != TaskState.awaitingConfirm; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(task.state, TaskState.awaitingConfirm);
      } finally {
        Config.dirOverride = oldOverride;
      }
    });

    test('gdata 缺失体积或返回 0 时，预览阶段从画廊页 #gdd 回填体积并正确估算', () async {
      final dir = await Directory.systemTemp.createTemp('coord_size_backfill_');
      final oldOverride = Config.dirOverride;
      Config.dirOverride = dir.path;
      addTearDown(() async {
        Config.dirOverride = oldOverride;
        await dir.delete(recursive: true);
      });
      await const TagDb(
        namespaces: {'artist': '作者'},
        tags: {'artist:demo': '示例'},
        version: 'test',
      ).save(Config.dataDirPath);
      final adapter = _MetadataPauseAdapter(
        pauseOn: 'none',
        gdataFilesize: 0,
        gdataPosted: null,
        galleryHtml: '''
<html><body>
<div id="gd1"><img src="https://ehgt.org/t/01/02/cover.jpg"/></div>
<div id="gdd"><table>
  <tr><td class="gdt1">Posted:</td><td class="gdt2">2024-06-01 12:34</td></tr>
  <tr><td class="gdt1">File Size:</td><td class="gdt2">80.00 MiB</td></tr>
  <tr><td class="gdt1">Length:</td><td class="gdt2">35 pages</td></tr>
</table></div>
</body></html>
''',
      );
      final c = Coordinator(
        config: const Config(),
        maxConcurrency: 1,
        persistJobs: false,
        jobsDir: dir.path,
        galleryAccount: (id, site) => Account(
          id: 'venera:ehentai:$id',
          name: id,
          throttleSeconds: 0,
        ),
        ehClientFactory: (account, session, limiter, cancelToken) => EhClient(
          session: session,
          limiter: limiter,
          cancelToken: cancelToken,
          retryAttempts: 1,
          dio: Dio()..httpClientAdapter = adapter,
        ),
      );
      addTearDown(c.dispose);

      final previews = <Map<String, dynamic>>[];
      final sub = c.events.listen((event) {
        if (event.type == 'preview' && event.data?['preview'] is Map) {
          previews.add(Map<String, dynamic>.from(event.data!['preview'] as Map));
        }
      });
      addTearDown(sub.cancel);

      final task = c.submit(
        'https://e-hentai.org/g/123456/abcdef1234/',
        const ConvertOptions(
          mode: 'direct',
          imageSize: 'resample',
          requireConfirm: true,
          galleryProfileId: 'default',
        ),
      );
      for (var i = 0; i < 80 && task.state != TaskState.awaitingConfirm; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(task.state, TaskState.awaitingConfirm);
      expect(task.meta?.filesize, 80 * 1024 * 1024);
      expect(
        task.meta?.posted,
        DateTime.utc(2024, 6, 1, 12, 34).millisecondsSinceEpoch ~/ 1000,
      );
      expect(previews, hasLength(1));
      final p = previews.single;
      expect(p['original_filesize'], 80 * 1024 * 1024);
      expect(p['original_size_human'], '80.0 MB');
      expect(p['size_estimated'], isTrue);
      expect(p['size_human'], isNotNull);
      expect(p['filesize'], lessThan(80 * 1024 * 1024));
    });
  });
}
