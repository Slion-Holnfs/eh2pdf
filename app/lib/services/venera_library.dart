import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:enough_convert/enough_convert.dart';
import 'package:flutter_qjs/flutter_qjs.dart';
import 'package:html/dom.dart';
import 'package:html/parser.dart' as html;
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:pointycastle/export.dart' as pc;
import 'package:uuid/uuid.dart';

part 'venera_host.dart';
part 'venera_runtime.dart';

class VeneraSource {
  const VeneraSource(this.key, this.name, this.version, this.scriptUrl);
  final String key, name, version, scriptUrl;
}

class VeneraBook {
  const VeneraBook(this.id, this.title);
  final String id, title;
}

class VeneraDetails extends VeneraBook {
  const VeneraDetails(super.id, super.title, this.chapters);
  final List<VeneraBook> chapters;
}

const _defaultIndex =
    'https://raw.githubusercontent.com/venera-app/venera-configs/main/index.json';
const _sdkUrl =
    'https://raw.githubusercontent.com/venera-app/venera-prime/056a419a504258e6c6352871f9c888b3fd5bc2f4/assets/init.js';
const _sdkDigest =
    'bd9066a761b8aa0d7fa156c69917138072166c80667f7505d09fd26464bedc3a';

Uri _networkUri(String raw) {
  final uri = Uri.parse(raw.trim());
  if (!{'https', 'http'}.contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    throw const FormatException('需要 HTTP 或 HTTPS 地址');
  }
  return uri;
}

Uri repositoryIndex(String value) {
  final u = _networkUri(value);
  final parts = u.pathSegments.where((e) => e.isNotEmpty).toList();
  if (u.host.toLowerCase() == 'github.com' && parts.length >= 2) {
    final repo = parts[1].replaceFirst(RegExp(r'\.git$'), '');
    var path = ['HEAD', 'index.json'];
    if (parts.length >= 4 && {'blob', 'tree', 'raw'}.contains(parts[2])) {
      path = parts.sublist(3);
      if (parts[2] == 'tree') path.add('index.json');
    }
    return Uri.https(
      'raw.githubusercontent.com',
      [parts[0], repo, ...path].join('/'),
    );
  }
  if (u.path.endsWith('.json') || u.hasQuery) return u;
  return u.replace(path: p.url.join(u.path, 'index.json'));
}

(String?, String?) _networkSettings() {
  final s = Config.load().settings;
  return (s.globalProxy, s.userAgent);
}

HttpClient _client((String?, String?) settings) {
  final http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 20)
    ..userAgent = settings.$2 ?? EhSession.defaultUserAgent;
  final proxy = settings.$1;
  if (proxy != null) {
    final directive = EhClient.proxyDirective(proxy);
    if (directive != null) http.findProxy = (_) => directive;
  }
  return http;
}

String _hash(String value) => sha256.convert(utf8.encode(value)).toString();
void _atomic(File file, List<int> data) {
  file.parent.createSync(recursive: true);
  final tmp = File('${file.path}.${const Uuid().v4()}.tmp');
  try {
    tmp.writeAsBytesSync(data);
    tmp.renameSync(file.path);
  } finally {
    if (tmp.existsSync()) tmp.deleteSync();
  }
}

File _slot(Directory dir, String group, String name) =>
    File(p.join(dir.path, group, _hash(name)));
dynamic _read(File file) =>
    file.existsSync() ? jsonDecode(file.readAsStringSync()) : null;
void _write(File file, dynamic value) =>
    _atomic(file, utf8.encode(jsonEncode(value)));

class VeneraLibrary {
  const VeneraLibrary();
  static const instance = VeneraLibrary();
  Directory get _dir => Directory(p.join(Config.dataDirPath, 'venera'));
  Future<List<String>> repositories() async =>
      (_read(File(p.join(_dir.path, 'repositories.json'))) as List?)
          ?.cast<String>() ??
      [_defaultIndex];
  Future<void> setRepositories(List<String> values) async {
    final seen = <String>{};
    final unique = values
        .where((v) => seen.add(repositoryIndex(v).toString()))
        .toList();
    _write(File(p.join(_dir.path, 'repositories.json')), unique);
  }

  Future<List<VeneraSource>> catalog(String repository) async {
    final url = repositoryIndex(repository);
    final cache = _slot(_dir, 'indexes', url.toString());
    List<VeneraSource> parse(String body) {
      final rows = jsonDecode(body) as List;
      final results = <String, VeneraSource>{};
      for (final row in rows.whereType<Map>()) {
        final key = row['key'],
            name = row['name'],
            path = (row['url'] is String && row['url'].trim().isNotEmpty)
                ? row['url']
                : row['fileName'];
        if (key is! String ||
            key.isEmpty ||
            name is! String ||
            path is! String ||
            path.isEmpty) {
          continue;
        }
        Uri script;
        try {
          script = _networkUri(url.resolve(path.trim()).toString());
        } on FormatException {
          continue;
        }
        results.putIfAbsent(
          key,
          () => VeneraSource(
            key,
            name,
            row['version']?.toString() ?? '',
            script.toString(),
          ),
        );
      }
      return results.values.toList();
    }

    final http = _client(_networkSettings());
    try {
      final raw = await _fetch(http, url);
      final result = parse(utf8.decode(raw));
      _atomic(cache, raw);
      return result;
    } catch (_) {
      if (cache.existsSync()) return parse(cache.readAsStringSync());
      rethrow;
    } finally {
      http.close(force: true);
    }
  }

  Future<dynamic> _call(
    VeneraSource source,
    String operation, [
    List args = const [],
  ]) => _runSource(_dir.path, source, operation, args);
  Future<List<VeneraBook>> search(
    VeneraSource source,
    String query,
    int page,
  ) async => _books(await _call(source, 'search', [query, page]));
  List<VeneraBook> _books(List rows) => [
    for (final r in rows) VeneraBook(r[0] as String, r[1] as String),
  ];
  Future<VeneraDetails> details(VeneraSource source, String input) async {
    final r = await _call(source, 'details', [input.trim()]);
    return VeneraDetails(r[0], r[1], _books(r[2]));
  }

  Future<Map<String, dynamic>> settings(VeneraSource s) async =>
      Map<String, dynamic>.from(await _call(s, 'settings'));
  Future<void> saveSettings(VeneraSource s, Map<String, dynamic> values) async {
    final dir = _profile(_dir, s);
    for (final e in values.entries) {
      _write(_slot(dir, 'settings', e.key), e.value);
    }
  }

  Future<List<String>> loginFields(VeneraSource s) async =>
      (await _call(s, 'fields') as List).cast<String>();
  Future<void> login(VeneraSource s, List<String> values) async {
    await _call(s, 'login', values);
  }

  Future<List<String>> download(
    SourceRequest request,
    Directory destination,
    CancelToken cancel,
    void Function(int, int) progress,
  ) async {
    final s = VeneraSource(
      request.key,
      request.key,
      request.version,
      request.scriptUrl,
    );
    final result = await _runSource(
      _dir.path,
      s,
      'download',
      [request.comicId, request.chapterId, destination.path],
      cancel: cancel,
      progress: progress,
    );
    return (result as List).cast<String>();
  }
}

Directory _profile(Directory root, VeneraSource s) {
  final parent = Directory(p.join(root.path, 'profiles'))
    ..createSync(recursive: true);
  final profile = Directory(
    p.join(parent.path, _hash(jsonEncode([s.key, s.scriptUrl]))),
  );
  if (!profile.existsSync()) {
    // createTemp uses a private directory mode on POSIX, including for login data.
    final temp = parent.createTempSync('.new-');
    try {
      temp.renameSync(profile.path);
    } on FileSystemException {
      if (!profile.existsSync()) rethrow;
    } finally {
      if (temp.existsSync()) temp.deleteSync();
    }
  }
  return profile;
}

Future<dynamic> _runSource(
  String root,
  VeneraSource s,
  String op,
  List args, {
  CancelToken? cancel,
  void Function(int, int)? progress,
}) async {
  final port = ReceivePort(), result = Completer<dynamic>();
  final idle = Duration(minutes: op == 'download' ? 3 : 2);
  Timer? timer, deadline;
  SendPort? control;
  Object? interrupted;
  void abort(Object error) {
    if (result.isCompleted || interrupted != null) return;
    interrupted = error;
    control?.send(null);
    deadline = Timer(const Duration(seconds: 3), () {
      if (!result.isCompleted) result.completeError(error);
    });
  }

  void heartbeat() {
    timer?.cancel();
    timer = Timer(idle, () => abort(TimeoutException('图源响应超时')));
  }

  final sub = port.listen((event) {
    if (result.isCompleted) return;
    if (event == null) {
      result.completeError(interrupted ?? StateError('图源进程意外退出'));
      return;
    }
    if (event is! List || event.length < 2) return;
    heartbeat();
    switch (event[0]) {
      case 'control':
        control = event[1];
        if (interrupted != null) control!.send(null);
      case 'progress':
        if (interrupted == null) progress?.call(event[1], event[2]);
      case 'result':
        if (interrupted != null) {
          result.completeError(interrupted!);
        } else {
          result.complete(event[1]);
        }
      case 'error':
        result.completeError(interrupted ?? StateError(event[1]));
      default:
        result.completeError(StateError(event.first.toString()));
    }
  });
  final worker = await Isolate.spawn(
    _sourceWorker,
    [root, s, op, args, port.sendPort, _networkSettings()],
    onError: port.sendPort,
    onExit: port.sendPort,
  );
  heartbeat();
  if (cancel != null) unawaited(cancel.whenCancel.then(abort));
  try {
    return await result.future;
  } finally {
    timer?.cancel();
    deadline?.cancel();
    await sub.cancel();
    port.close();
    worker.kill(priority: Isolate.immediate);
  }
}

Future<void> _sourceWorker(List request) async {
  final port = request[4] as SendPort;
  final runtime = _Runtime(Directory(request[0]), request[1], request[5]);
  final control = ReceivePort();
  final interrupted = Completer<void>();
  control.listen((_) {
    runtime.host.stop();
    if (!interrupted.isCompleted) interrupted.complete();
  });
  port.send(['control', control.sendPort]);
  Future<dynamic> run() async {
    await runtime.open();
    if (runtime.host.stopped) throw StateError('已取消');
    if (request[2] == 'download') {
      final a = request[3] as List;
      return runtime.download(
        a[0],
        a[1],
        Directory(a[2]),
        (i, n) => port.send(['progress', i, n]),
      );
    }
    return runtime.call(request[2], request[3]);
  }

  List response;
  try {
    response = [
      'result',
      await Future.any([
        run(),
        interrupted.future.then((_) => throw StateError('已取消')),
      ]),
    ];
  } catch (e) {
    response = ['error', e.toString()];
  }
  try {
    await runtime.close();
  } catch (e) {
    response = ['error', e.toString()];
  }
  control.close();
  Isolate.exit(port, response);
}
