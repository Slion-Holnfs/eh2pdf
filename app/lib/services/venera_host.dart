part of 'venera_library.dart';

final _credentialHeader = RegExp(
  r'authorization|token|api[-_]?key|session|^cookie$',
  caseSensitive: false,
);
final _credentialQuery = RegExp(
  r'^(?:access[-_]?token|api[-_]?key|token)$',
  caseSensitive: false,
);

Future<Uint8List> _readBody(
  Stream<List<int>> response,
  int limit, {
  void Function(int)? onChunk,
}) async {
  final buffer = BytesBuilder(copy: false);
  await for (final chunk in response.timeout(const Duration(seconds: 45))) {
    if (buffer.length + chunk.length > limit) throw StateError('图源响应超过大小限制');
    buffer.add(chunk);
    onChunk?.call(chunk.length);
  }
  return buffer.takeBytes();
}

Future<Uint8List> _fetch(
  HttpClientAdapter transport,
  Uri uri,
  String userAgent,
) async {
  final response = await transport.fetch(
    RequestOptions(
      path: uri.toString(),
      headers: {HttpHeaders.userAgentHeader: userAgent},
      connectTimeout: _sourceConnectTimeout,
      receiveTimeout: const Duration(seconds: 35),
    ),
    null,
    null,
  );
  if (response.statusCode != 200) {
    await response.stream.listen(null).cancel();
    throw HttpException('HTTP ${response.statusCode}', uri: uri);
  }
  return _readBody(response.stream, 8 << 20);
}

class _Host {
  _Host(
    this.dir,
    this.settingsDir,
    _NetworkSettings network,
    this.trackSession,
    this.taskSettings,
    this.validateAccount, {
    this.gallery,
    this.source,
  }) : transport = _client(network, picacg: source?.isOfficialPicacg ?? false),
       userAgent = network.userAgent ?? EhSession.defaultUserAgent,
       cookies = _Cookies(Directory(p.join(dir.path, 'cookies')));
  final _GalleryDocuments? gallery;
  final VeneraSource? source;
  final String userAgent;
  VeneraLoginConnectionException? loginConnectionError;
  PicacgLoginException? picacgLoginError;
  void Function()? onCountProgress;
  void Function(int)? onDownloadChunk;
  bool Function()? claimDaily;
  void Function()? onDailyFinished;
  void Function(String)? onDailyNotice;
  void Function(String)? onSettingMessage;
  VeneraSettingDialog? onSettingDialog;
  late Map? _wnacgBrowserAgent =
      _read(_slot(dir, 'data', '_wnacgAgent')) as Map?;
  final Directory dir, settingsDir;
  final _Cookies cookies;
  final HttpClientAdapter transport;
  final docs = <int, _Html>{};
  final images = <img.Image>[];
  final random = Random.secure();

  late final Map<String, dynamic> settings =
      (_read(_settingsFile(settingsDir)) as Map?)?.cast<String, dynamic>() ??
      {};
  final Map<String, Object?> taskSettings;
  final bool trackSession;
  final void Function() validateAccount;
  void checkSession() {
    validateAccount();
    if (stopped ||
        (trackSession && _activeSession(settingsDir).path != dir.path)) {
      throw StateError('图源账号会话已结束');
    }
  }

  String operation = 'thumbnail';
  bool _dailyClaimed = false;
  String get _logScope => source == null ? 'venera' : 'venera/${source!.key}';
  bool stopped = false;
  // Non-null only while a user-initiated availability probe runs.
  List<int>? probeResponses;
  bool probingAccount = false;
  bool renewingLogin = false;
  bool probeSentCredentials = false;
  final pending = <Future<dynamic>>{};
  final timers = <Timer, Completer<void>>{};
  void stop() {
    stopped = true;
    transport.close(force: true);
    for (final entry in timers.entries) {
      entry.key.cancel();
      entry.value.complete();
    }
    timers.clear();
  }

  Future<void> drain() async {
    stop();
    while (pending.isNotEmpty) {
      await Future.wait(
        pending.toList().map((f) => f.then<void>((_) {}, onError: (_, _) {})),
      );
    }
    await Future<void>.delayed(Duration.zero);
  }

  Future<void> delay(int millis) {
    final done = Completer<void>();
    late final Timer timer;
    timer = Timer(Duration(milliseconds: millis.clamp(0, 60000)), () {
      timers.remove(timer);
      done.complete();
    });
    timers[timer] = done;
    return done.future;
  }

  void _freeJsHandles(dynamic value) {
    if (value is JSInvokable) {
      value.free();
    } else if (value is Map) {
      for (final item in value.values) {
        _freeJsHandles(item);
      }
    } else if (value is List) {
      for (final item in value) {
        _freeJsHandles(item);
      }
    }
  }

  dynamic message(dynamic input) {
    try {
      if (stopped) throw StateError('图源已关闭');
      final value = _dispatch(input as Map);
      if (value is Future) {
        pending.add(value);
        unawaited(
          value.then<void>(
            (_) {
              pending.remove(value);
            },
            onError: (_, _) {
              pending.remove(value);
            },
          ),
        );
      }
      return value;
    } finally {
      _freeJsHandles(input);
    }
  }

  dynamic _dispatch(Map m) {
    File slot(String type, String key) => _slot(dir, type, key);
    switch (m['method']) {
      case 'claim_daily':
        checkSession();
        final claimed = claimDaily?.call() ?? false;
        if (claimed) _dailyClaimed = true;
        return claimed;
      case 'daily_failure':
        Diagnostics.log(
          'warning',
          _logScope,
          '每日任务未完成，将在下次使用图源时重试',
        );
        return null;
      case 'daily_finished':
        _dailyClaimed = false;
        onDailyFinished?.call();
        return null;
      case 'daily_notice':
        checkSession();
        if (_dailyClaimed) {
          final text = (m['message'] as String).trim();
          if (text.isNotEmpty) {
            onDailyNotice?.call(text);
            Diagnostics.log('info', _logScope, '图源已返回每日任务通知');
          }
        }
        return null;
      case 'setting_dialog':
        checkSession();
        final show = onSettingDialog;
        if (show == null) throw StateError('当前操作无法显示图源对话框');
        return show(
          m['title'] as String,
          m['content'] as String,
          (m['actions'] as List)
              .map((a) => Map<String, String>.from(a as Map))
              .toList(),
        );
      case 'count_progress':
        onCountProgress?.call();
        return null;
      case 'probe_page':
        return _probePage(m['url'] as String);
      case 'probe_begin':
        probingAccount = m['account'] == true;
        probeSentCredentials = false;
        probeResponses = [];
        return null;
      case 'probe_authenticated':
        return probeSentCredentials;
      case 'probe_responses':
        return probeResponses ?? const <int>[];
      case 'http':
        return network(m);
      case 'gallery_detail':
        return gallery?.detail(m['id'].toString());
      case 'gallery_previews':
        return gallery?.previews(
              this,
              (m['ids'] as List).cast<String>(),
              details: m['details'] == true,
              listTags: m['tags'] as Map? ?? const {},
            ) ??
            const {};
      case 'load_data':
        return _read(slot('data', m['data_key']));
      case 'save_data':
        checkSession();
        _write(slot('data', m['data_key']), m['data']);
        return null;
      case 'delete_data':
        checkSession();
        final file = slot('data', m['data_key']);
        if (file.existsSync()) file.deleteSync();
        return null;
      case 'load_setting':
        final key = m['setting_key'] as String;
        if (taskSettings.containsKey(key)) return taskSettings[key];
        return settings.putIfAbsent(
          key,
          () => _read(_slot(settingsDir, 'settings', key)),
        );
      case 'cursor':
        return _read(slot('cursor', m['key']));
      case 'cursor_save':
        checkSession();
        _write(slot('cursor', m['key']), m['data']);
        return null;
      case 'isLogged':
        return _read(slot('state', 'login')) == true;
      case 'renewing_login':
        checkSession();
        renewingLogin = m['active'] == true;
        return null;
      case 'signed_out':
        checkSession();
        _write(slot('state', 'login'), false);
        return null;
      case 'web_login_origin':
        final url = _loginUri(m['url']);
        final expected = m['expectedOrigin'];
        if (expected != null && url.origin != expected) {
          throw StateError('登录站点已变更，请重新打开登录页');
        }
        return null;
      case 'import_web_session':
        return importWebSession(m);
      case 'wnacg_session':
        if (source?.isOfficialWnacg != true) {
          throw UnsupportedError('wnacg_session');
        }
        return _wnacgSession(m);
      case 'browser_page':
        checkSession();
        final page = m['page'] as Map;
        final login = _loginUri(m['loginUrl']);
        final url = _loginUri(page['url'], initial: login);
        if (url.origin != login.origin) {
          throw const FormatException('登录页面来源已改变');
        }
        for (final raw in page['cookies'] as List) {
          final c = Cookie(raw['name'], raw['value'])
            ..domain = raw['domain']
            ..path = raw['path'] ?? '/'
            ..secure = raw['secure'] == true
            ..httpOnly = raw['httpOnly'] == true;
          if (raw['expires'] is int) {
            c.expires = DateTime.fromMillisecondsSinceEpoch(
              raw['expires'],
              isUtc: true,
            );
          }
          cookies.store(url, c);
        }
        _write(
          slot('data', '_localStorage'),
          Map<String, String>.from(page['localStorage']),
        );
        return null;
      case 'signed_in':
        checkSession();
        _write(slot('state', 'login'), true);
        return null;
      case 'uuid':
        return const Uuid().v1();
      case 'getPlatform':
        return Platform.operatingSystem;
      case 'getLocale':
        return Platform.localeName.split('.').first;
      case 'delay':
        return delay((m['time'] as num).toInt());
      case 'log':
        if (Diagnostics.sink != null) {
          final level = diagnosticLevel(
            m['level'] is String ? m['level'] : 'info',
          );
          final content = m['content'];
          // Source consoles sometimes dump cookie jars, login bodies or all settings.
          // Object payloads and credential-handling operations get a marker only.
          final plain =
              content is String &&
              !_privateOperation(operation) &&
              !RegExp(r'^\s*[\[{<]').hasMatch(content);
          Diagnostics.log(
            level,
            _logScope,
            plain ? '$operation · JS · $content' : '$operation · JS $level',
          );
        }
        return null;
      case 'random':
        final min = m['min'] as num, max = m['max'] as num;
        return m['type'] == 'int'
            ? min.toInt() + random.nextInt((max - min).toInt() + 1)
            : min + random.nextDouble() * (max - min);
      case 'html':
        final id = (m['doc'] ?? m['key']) as int;
        if (m['function'] == 'parse') {
          if (docs.length >= 32) docs.remove(docs.keys.first);
          final body = m['data'] as String;
          final document = html.parse(body);
          gallery?.parsed(body, document);
          docs[id] = _Html(document);
          return null;
        }
        if (m['function'] == 'dispose') {
          docs.remove(id);
          return null;
        }
        return docs[id]!.access(m);
      case 'cookie':
        checkSession();
        final url = _networkUri(m['url']);
        switch (m['function']) {
          case 'get':
            return cookies.forUrl(url);
          case 'delete':
            cookies.remove(url);
            return null;
          case 'set':
            for (final c in m['cookies']) {
              final cookie = Cookie(c['name'], c['value'])
                ..domain = c['domain']
                ..path = c['path'];
              cookies.store(url, cookie);
            }
            return null;
        }
      case 'convert':
        return _convert(m);
      case 'image_open':
        images.clear();
        final decoder = img.findDecoderForData(m['bytes']);
        final info = decoder?.startDecode(m['bytes']);
        if (info == null || info.width * info.height > 32 * 1024 * 1024) {
          throw StateError('无法处理该图片尺寸');
        }
        images.add(decoder!.decodeFrame(0)!);
        return 0;
      case 'image_output':
        return img.encodePng(images[m['key']]);
      case 'image_close':
        images.clear();
        return null;
      case 'image':
        return _image(m);
      case 'UI':
        if (m['function'] == 'showMessage') {
          onSettingMessage?.call(m['message'].toString());
          return null;
        }
        if (m['function'] == 'showLoading' ||
            m['function'] == 'cancelLoading') {
          return 0;
        }
        throw UnsupportedError('此图源需要交互窗口 (${m['function']})');
    }
    throw UnsupportedError('图源接口 ${m['method']}');
  }

  Future<Map> importWebSession(Map m) async {
    final url = _loginUri(m['url']);
    final fields = _webFields(url);
    final values = Map<String, String>.from(m['values']);
    if (values.length != fields.length ||
        fields.any((f) => values[f]?.trim().isEmpty ?? true)) {
      throw const FormatException('登录字段不完整');
    }
    if (url.host == 'www.creative-comic.tw') {
      _write(_slot(dir, 'data', '_localStorage'), values);
      return {'probe': false};
    }
    final name = fields.length == 1
        ? fields.first
        : values[fields.first]!.trim();
    final cookie = Cookie(name, values[fields.last]!.trim())
      ..path = '/'
      ..secure = url.scheme == 'https';
    cookies.store(url, cookie);
    if (url.host == 'nhentai.net') {
      // This provider verifies its API token on the authenticated favorites endpoint.
      return {'probe': false};
    }
    final result = await network({'url': url.toString(), 'http_method': 'GET'});
    final landing = _loginUri(result['url'], initial: url);
    if (result['status'] != 200 || landing.origin != url.origin) {
      throw StateError('登录站点未确认此会话');
    }
    return {
      'probe': true,
      'url': landing.toString(),
      'title':
          html
              .parse(result['body'] as String)
              .querySelector('title')
              ?.text
              .trim() ??
          '',
    };
  }

  Future<Map<String, String>> _probePage(String url) async {
    final r = await network({
      'url': url,
      'http_method': 'GET',
    }, maxBytes: 4 << 20);
    return {
      'url': r['url'] as String,
      'title':
          html.parse(r['body'] as String).querySelector('title')?.text.trim() ??
          '',
    };
  }

  Future<bool> _wnacgSession(Map request) async {
    checkSession();
    final site = _loginUri(request['url']);
    if (request['expectedOrigin'] != null &&
        site.origin != request['expectedOrigin']) {
      throw StateError('登录站点已变更，请重新打开登录页');
    }
    final browserPage = request['page'] as Map?;
    if (browserPage != null) {
      final pageUrl = _loginUri(browserPage['url'], initial: site);
      if (pageUrl.origin != site.origin) {
        return false;
      }
      final agent = browserPage['userAgent'];
      if (agent is String &&
          agent.isNotEmpty &&
          agent.length <= 512 &&
          !agent.contains(RegExp(r'[\x00-\x1f\x7f]'))) {
        _wnacgBrowserAgent = {'origin': site.origin, 'value': agent};
        _write(_slot(dir, 'data', '_wnacgAgent'), _wnacgBrowserAgent);
      }
    }
    final header = request['cookie'] as String?;
    if (header != null) {
      // Import request cookies for this host only. Session publication is transactional.
      var value = header.trim();
      if (value.toLowerCase().startsWith('cookie:')) {
        value = value.substring(7).trim();
      }
      if (value.isEmpty ||
          value.length > 16384 ||
          value.contains(RegExp(r'[\r\n]'))) {
        throw const FormatException('Cookie 格式无效');
      }
      for (final item in value.split(';')) {
        if (item.trim().isEmpty) continue;
        final i = item.indexOf('=');
        if (i < 1) throw const FormatException('Cookie 格式无效');
        late Cookie cookie;
        try {
          cookie =
              Cookie(item.substring(0, i).trim(), item.substring(i + 1).trim())
                ..path = '/'
                ..secure = site.isScheme('https');
        } catch (_) {
          throw const FormatException('Cookie 格式无效');
        }
        cookies.store(site, cookie);
      }
    }
    final target = site.resolve('/users-users_fav.html');
    final sessionCookies = cookies.forUrl(target);
    // A signed-in page in the isolated browser provides direct evidence when
    // the site challenges a separate HTTP client. Clearance alone proves nothing.
    if (!sessionCookies.any(wnacgSessionCookie)) return false;
    final membership = browserPage?['wnacgMembership'];
    if (membership is bool) return membership;
    final loginForm = browserPage?['hasLoginForm'] == true;
    final browserConfirmed =
        !loginForm && browserPage?['hasAccountLogout'] == true;
    var sawGuest = false;
    for (final uri in [target, site.resolve('/users-addfav-id-210814.html')]) {
      final result = await network(
        {'url': uri.toString(), 'http_method': 'GET'},
        maxBytes: 4 << 20,
        sameOrigin: true,
      );
      final status = result['status'] as int;
      if (status == 401) {
        sawGuest = true;
        continue;
      }
      if (status == 404) continue;
      if (status != 200) {
        if (loginForm && status == 403) return false;
        if (browserConfirmed &&
            (status == 403 || status == 429 || status == 503)) {
          return true;
        }
        throw HttpException('HTTP $status', uri: uri);
      }
      final page = html.parse(result['body'] as String);
      final landing = _loginUri(result['url'], initial: site);
      if (landing.path.startsWith('/users-login') ||
          RegExp(r'[沒没]有[權权]限.{0,12}登[錄录陸陆]').hasMatch(page.body?.text ?? '')) {
        sawGuest = true;
        continue;
      }
      if (landing.path != uri.path) continue;
      if (page.querySelector(wnacgMemberControls) != null) return true;
      if (page.querySelector(wnacgLoginForm) != null) {
        sawGuest = true;
        continue;
      }
      if (uri.path.startsWith('/users-addfav-') &&
          (page.body?.text.contains('收藏') ?? false) &&
          page.querySelector(wnacgFolderOptions) != null) {
        return true;
      }
      for (final link in page.querySelectorAll(
        'a[href*="users-logout"], [onclick*="users-logout"]',
      )) {
        final href = Uri.tryParse(link.attributes['href'] ?? '');
        final action =
            link.attributes['onclick'] ??
            (href?.isScheme('javascript') == true
                ? link.attributes['href']
                : null);
        if (action != null &&
            RegExp(r'''["']/users-logout\.html(?:[?#][^"']*)?["']''')
                .hasMatch(action)) {
          return true;
        }
        if (href == null) continue;
        final url = landing.resolveUri(href);
        if ((url.isScheme('https') || url.isScheme('http')) &&
            url.hasAuthority &&
            url.host.isNotEmpty &&
            url.origin == site.origin &&
            url.path == '/users-logout.html') {
          return true;
        }
      }
    }
    if (sawGuest) return false;
    if (browserConfirmed) return true;
    throw StateError('站点未能确认当前账号的登录状态');
  }

  void _recordLoginTransportError(Uri uri, Object error) {
    final type = error is DioException ? error.type : null;
    final cause = error is DioException ? error.error ?? error : error;
    if (cause is! TlsException &&
        cause is! SocketException &&
        cause is! TimeoutException &&
        cause is! HttpException &&
        !const {
          DioExceptionType.connectionError,
          DioExceptionType.connectionTimeout,
          DioExceptionType.sendTimeout,
          DioExceptionType.receiveTimeout,
          DioExceptionType.badCertificate,
        }.contains(type)) {
      return;
    }
    final reason = cause.toString().toUpperCase();
    loginConnectionError = VeneraLoginConnectionException(
      uri.host,
      certificateFailure:
          type == DioExceptionType.badCertificate ||
          (cause is TlsException &&
              (reason.contains('CERTIFICATE') ||
                  reason.contains('UNKNOWN_CA'))),
    );
  }

  Future<Uint8List> fetchScript(Uri uri) => _fetch(transport, uri, userAgent);

  Future<ResponseBody> _send(
    String method,
    Uri uri,
    Headers headers,
    List<int>? body,
    bool picacgLogin, {
    Duration? receiveTimeout,
  }) async {
    final bytes = body == null
        ? null
        : (body is Uint8List ? body : Uint8List.fromList(body));
    final options = RequestOptions(
      method: method,
      path: uri.toString(),
      extra: {if (picacgLogin) sourceRetryGuard: checkSession},
      headers: {
        HttpHeaders.userAgentHeader: userAgent,
        if (bytes != null) HttpHeaders.contentLengthHeader: bytes.length,
        for (final field in headers.map.entries)
          field.key: field.key.toLowerCase() == HttpHeaders.contentTypeHeader
              ? headers.value(field.key)
              : field.value,
      },
      connectTimeout: receiveTimeout != null && receiveTimeout < _sourceConnectTimeout
          ? receiveTimeout
          : _sourceConnectTimeout,
      receiveTimeout: receiveTimeout ?? const Duration(seconds: 40),
      followRedirects: false,
      preserveHeaderCase: true,
    );
    try {
      return await transport.fetch(
        options,
        bytes == null ? null : Stream.value(bytes),
        null,
      );
    } catch (error) {
      if (picacgLogin) _recordLoginTransportError(uri, error);
      rethrow;
    }
  }

  Future<Map> network(
    Map m, {
    Future<void> Function(ResponseBody)? streamTo,
    int maxBytes = 64 << 20,
    bool sameOrigin = false,
    Duration? receiveTimeout,
  }) async {
    final watch = Stopwatch()..start();
    final method = m['http_method'];
    final uri = Uri.tryParse(m['url'] is String ? m['url'] : '');
    final host = uri?.host ?? '';
    try {
      final response = await _networkRequest(
        m,
        streamTo: streamTo,
        maxBytes: maxBytes,
        sameOrigin: sameOrigin,
        receiveTimeout: receiveTimeout,
      );
      Diagnostics.log(
        'debug',
        _logScope,
        '$operation · $method $host · HTTP ${response['status']} · ${watch.elapsedMilliseconds} ms',
      );
      return response;
    } catch (e, st) {
      if (!stopped && e is! DownloadInterrupt) {
        // Request headers, request/response bodies and login form values never enter this event.
        Diagnostics.log(
          'warning',
          _logScope,
          '$operation · $method $host · ${watch.elapsedMilliseconds} ms',
          error:
              e is DioException ||
                  e is SocketException ||
                  e is TlsException ||
                  e is TimeoutException
              ? e
              : e.runtimeType,
          stackTrace: st,
        );
      }
      rethrow;
    }
  }

  Future<String> downloadImage(
    String url,
    int number,
    String base,
    void Function(int)? onChunk, {
    Map<String, dynamic>? headers,
  }) {
    if (stopped) return Future<String>.error(StateError('图源已关闭'));
    final future = _downloadImage(
      url,
      number,
      base,
      onChunk,
      headers: headers,
    );
    pending.add(future);
    unawaited(
      future.then<void>(
        (_) {
          pending.remove(future);
        },
        onError: (_, _) {
          pending.remove(future);
        },
      ),
    );
    return future;
  }

  Future<String> _downloadImage(
    String url,
    int number,
    String base,
    void Function(int)? onChunk, {
    Map<String, dynamic>? headers,
  }) async {
    final temporary = File('$base.${const Uuid().v4()}.tmp');
    final header = Uint8List(12);
    var received = 0;
    try {
      await network(
        {
          'http_method': 'GET',
          'url': url,
          if (headers != null && headers.isNotEmpty) 'headers': headers,
          'bytes': true,
        },
        streamTo: (response) async {
          final status = response.statusCode;
          const limit = 64 << 20; // Same response limit as the SDK byte API.
          if (status < 200 || status >= 300 || response.contentLength > limit) {
            await response.stream.listen(null).cancel();
            if (status < 200 || status >= 300) throw HttpException('HTTP $status');
            throw StateError('图源响应超过大小限制');
          }
          final sink = temporary.openWrite();
          try {
            await sink.addStream(
              response.stream.timeout(const Duration(seconds: 45)).map((chunk) {
                if (stopped) throw StateError('已取消');
                if (received + chunk.length > limit) {
                  throw StateError('图源响应超过大小限制');
                }
                if (received < header.length) {
                  header.setRange(
                    received,
                    min(received + chunk.length, header.length),
                    chunk,
                  );
                }
                received += chunk.length;
                onChunk?.call(chunk.length);
                return chunk;
              }),
            );
          } finally {
            await sink.close();
          }
        },
      );
      final magic = Uint8List.sublistView(
        header, 0, min(received, header.length),
      );
      if (!isImageMagic(magic)) throw FormatException('第 $number 页未返回图片');
      final extension = detectImageExt(magic);
      checkSession();
      temporary.renameSync('$base.$extension');
      return extension;
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  }

  Future<int?> probeImageSize(
    String url, {
    Map<String, dynamic>? headers,
  }) {
    if (stopped) return Future<int?>.value(null);
    final future = _probeImageSize(url, headers: headers);
    pending.add(future);
    unawaited(
      future.then<void>(
        (_) {
          pending.remove(future);
        },
        onError: (_, _) {
          pending.remove(future);
        },
      ),
    );
    return future;
  }

  static bool _isNonImageContentType(Headers headers) {
    final ct =
        headers.value(HttpHeaders.contentTypeHeader)?.toLowerCase() ?? '';
    return ct.startsWith('text/html') ||
        ct.startsWith('application/xhtml') ||
        ct.startsWith('text/plain') ||
        ct.startsWith('application/json') ||
        ct.startsWith('text/xml') ||
        ct.startsWith('application/xml');
  }

  static int? _validProbedLength(int? value) =>
      value != null && value > 0 && value <= (64 << 20) ? value : null;

  static int? _extractContentLength(ResponseBody response) {
    final headers = Headers.fromMap(response.headers);
    if (_isNonImageContentType(headers)) return null;
    final encoding =
        headers.value(HttpHeaders.contentEncodingHeader)?.toLowerCase() ?? '';
    if (encoding.isNotEmpty && encoding != 'identity') return null;
    final fromHeader = int.tryParse(
      headers.value(HttpHeaders.contentLengthHeader)?.trim() ?? '',
    );
    return _validProbedLength(
      response.contentLength > 0 ? response.contentLength : fromHeader,
    );
  }

  static int? _extractContentRangeTotal(ResponseBody response) {
    final headers = Headers.fromMap(response.headers);
    if (_isNonImageContentType(headers)) return null;
    final range = headers.value(HttpHeaders.contentRangeHeader) ?? '';
    final match = RegExp(
      r'bytes\s+\d+-\d+/(\d+)',
      caseSensitive: false,
    ).firstMatch(range);
    if (match == null) return null;
    return _validProbedLength(int.tryParse(match[1]!));
  }

  Future<int?> _probeImageSize(
    String url, {
    Map<String, dynamic>? headers,
  }) async {
    const probeTimeout = Duration(seconds: 12);
    int? size;
    try {
      await network(
        {
          'http_method': 'HEAD',
          'url': url,
          if (headers != null && headers.isNotEmpty) 'headers': headers,
          'bytes': true,
        },
        receiveTimeout: probeTimeout,
        streamTo: (response) async {
          try {
            if (response.statusCode >= 200 && response.statusCode < 300) {
              size = _extractContentLength(response);
            }
          } finally {
            await response.stream.listen(null).cancel();
          }
        },
      );
      if (size != null) return size;
    } catch (_) {
      if (stopped) return null;
    }
    if (stopped) return null;
    try {
      final rangeHeaders = <String, dynamic>{
        ...?headers,
        'Range': 'bytes=0-0',
      };
      await network(
        {
          'http_method': 'GET',
          'url': url,
          'headers': rangeHeaders,
          'bytes': true,
        },
        receiveTimeout: probeTimeout,
        streamTo: (response) async {
          try {
            if (response.statusCode == HttpStatus.partialContent) {
              size = _extractContentRangeTotal(response);
            } else if (response.statusCode == HttpStatus.ok) {
              size = _extractContentLength(response);
            }
          } finally {
            await response.stream.listen(null).cancel();
          }
        },
      );
      return size;
    } catch (_) {
      return null;
    }
  }

  Future<Map> _networkRequest(
    Map m, {
    required Future<void> Function(ResponseBody)? streamTo,
    required int maxBytes,
    required bool sameOrigin,
    Duration? receiveTimeout,
  }) async {
    var uri = _networkUri(m['url']),
        method = (m['http_method'] as String).toUpperCase();
    final signingIn = renewingLogin || const {
      'login',
      'webLogin',
      'browserLogin',
      'probeAccount',
      'logout',
    }.contains(operation);
    if (signingIn && !isAllowedLoginUri(uri)) {
      throw const FormatException('登录地址无效');
    }
    var data = m['data'];
    Uri? galleryGet = method == 'GET' && source?.isEhGallery == true
        ? uri
        : null;
    final onChunk = onDownloadChunk;
    final headers = Map<String, dynamic>.from(m['headers'] ?? {});
    final picaLogin =
        source?.isOfficialPicacg == true &&
        method == 'POST' &&
        uri.path.endsWith('/auth/sign-in');
    if (picaLogin) {
      if (!uri.isScheme('https')) {
        throw const FormatException('Picacg 登录需要 HTTPS API 地址');
      }
      sameOrigin = true;
    }
    for (var hop = 0; hop <= 6; hop++) {
      checkSession();
      final outgoingHeaders = Headers();
      if (source?.isOfficialWnacg == true &&
          _wnacgBrowserAgent?['origin'] == uri.origin) {
        outgoingHeaders.set(
          HttpHeaders.userAgentHeader,
          _wnacgBrowserAgent!['value'],
        );
      }
      for (final h in headers.entries) {
        // The transport decodes gzip. A browser's broader Accept-Encoding
        // can otherwise leave compressed bytes in a source's JSON or HTML text.
        if (h.key.toLowerCase() == HttpHeaders.acceptEncodingHeader &&
            m['bytes'] != true &&
            streamTo == null &&
            h.value != null) {
          final values = h.value is List
              ? (h.value as List).join(',')
              : h.value.toString();
          final supported = values
              .split(',')
              .map((v) => v.trim())
              .where(
                (v) => const {
                  'gzip',
                  'identity',
                }.contains(v.split(';').first.trim().toLowerCase()),
              );
          outgoingHeaders.set(
            h.key,
            supported.isEmpty ? 'identity' : supported.join(', '),
          );
          continue;
        }
        if (h.value != null &&
            !{
              'host',
              'content-length',
              'connection',
              'transfer-encoding',
              'http_client',
            }.contains(h.key.toLowerCase())) {
          outgoingHeaders.set(h.key, h.value);
        }
      }
      // Scripts can add a preference cookie (e.g. nw=1) to a signed-in
      // request. Explicit names override the jar; the rest still belong to
      // the destination's domain/path and must be looked up again on redirect.
      final explicit = (outgoingHeaders['cookie'] ?? [])
          .expand((h) => h.split(';'))
          .map((e) => e.trim())
          .where((e) => e.indexOf('=') > 0)
          .toList();
      final names = explicit
          .map((e) => e.substring(0, e.indexOf('=')).trim())
          .toSet();
      final useJar =
          outgoingHeaders['cookie']?.any((h) => h.trim().isNotEmpty) ?? true;
      final outgoing = [
        ...explicit,
        if (useJar)
          for (final c in cookies.forUrl(uri))
            if (!names.contains(c['name'])) "${c['name']}=${c['value']}",
      ];
      if (outgoing.isNotEmpty) {
        outgoingHeaders.set('cookie', outgoing.join('; '));
      }
      late final hasCredentials =
          outgoingHeaders.map.entries.any(
            (h) => _credentialHeader.hasMatch(h.key) && h.value.any((v) => v.isNotEmpty),
          ) ||
          uri.queryParameters.keys.any(_credentialQuery.hasMatch);
      if (probingAccount && hasCredentials) probeSentCredentials = true;
      if (!uri.isScheme('https') && !isAllowedLoginUri(uri) && hasCredentials) {
        throw const FormatException('登录地址无效');
      }
      List<int>? bodyBytes;
      if (data != null && method != 'GET' && method != 'HEAD') {
        if (data is Uint8List) {
          bodyBytes = data;
        } else if (data is Map &&
            outgoingHeaders
                    .value('content-type')
                    ?.split(';')
                    .first
                    .trim()
                    .toLowerCase() ==
                'application/x-www-form-urlencoded') {
          bodyBytes = utf8.encode(
            Uri(
              queryParameters: data.map(
                (k, v) => MapEntry(k.toString(), v.toString()),
              ),
            ).query,
          );
        } else {
          bodyBytes = utf8.encode(data is String ? data : jsonEncode(data));
        }
      }
      final res = await _send(
        method,
        uri,
        outgoingHeaders,
        bodyBytes,
        picaLogin,
        receiveTimeout: receiveTimeout,
      );
      final responseFields = Headers.fromMap(res.headers);
      try {
        checkSession();
      } catch (_) {
        await res.stream.listen(null).cancel();
        rethrow;
      }
      if (res.statusCode >= 400) {
        Diagnostics.log(
          'warning',
          _logScope,
          '$operation · $method ${uri.host} · HTTP ${res.statusCode}',
        );
      }
      for (final value
          in responseFields[HttpHeaders.setCookieHeader] ?? const <String>[]) {
        late final Cookie cookie;
        try {
          cookie = Cookie.fromSetCookieValue(value);
        } on FormatException {
          continue;
        } on HttpException {
          // Invalid attributes in one cookie must not discard the response or
          // expose the Set-Cookie line via Dart's parser exception.
          continue;
        }
        cookies.store(uri, cookie);
      }
      final location = responseFields.value('location');
      if ([301, 302, 303, 307, 308].contains(res.statusCode) &&
          location != null) {
        final nextIsGet = res.statusCode == 303 ||
            ((res.statusCode == 301 || res.statusCode == 302) && method == 'POST');
        late final Uri next;
        try {
          next = _networkUri(uri.resolve(location).toString());
          if ((uri.isScheme('https') && !next.isScheme('https')) ||
              (signingIn && !isAllowedLoginUri(next, initial: uri))) {
            throw const HttpException('Invalid redirect');
          }
          final retainsCredentials = !nextIsGet &&
              bodyBytes != null &&
              (signingIn || hasCredentials);
          if (next.origin != uri.origin && (sameOrigin || retainsCredentials)) {
            throw StateError('登录站点重定向到了其他来源');
          }
        } catch (_) {
          await res.stream.listen(null).cancel();
          rethrow;
        }
        if (next.origin != uri.origin) {
          headers.removeWhere((name, _) => _credentialHeader.hasMatch(name));
        }
        if (nextIsGet) {
          method = 'GET';
          data = null;
        }
        await _readBody(res.stream, 1 << 20);
        if (galleryGet != null &&
            shouldResumeExGalleryGet(galleryGet, uri, next)) {
          uri = galleryGet;
          galleryGet = null;
        } else {
          uri = next;
        }
        continue;
      }
      if (streamTo != null) {
        probeResponses?.add(res.statusCode);
        await streamTo(res);
        return {'status': res.statusCode};
      }
      final bytes = await _readBody(
        res.stream,
        maxBytes,
        onChunk: res.statusCode >= 200 && res.statusCode < 300 ? onChunk : null,
      );
      checkSession();
      final responseHeaders = <String, String>{};
      responseFields.forEach(
        (name, values) => responseHeaders[name] = values.join(','),
      );
      final body = m['bytes'] == true
          ? bytes
          : utf8.decode(bytes, allowMalformed: true);
      var statusForScript = res.statusCode;
      if (picaLogin) {
        // The catalog discards every non-200 reason and includes the raw body
        // in one error. Inspect it here before it enters QuickJS.
        picacgLoginError = PicacgLoginException.fromResponse(
          res.statusCode,
          body is String ? body : utf8.decode(bytes, allowMalformed: true),
        );
        if (picacgLoginError != null) throw picacgLoginError!;
        statusForScript =
            HttpStatus.ok; // A successful response with a validated token.
      }
      if (probeResponses != null) {
        var status = res.statusCode;
        if (status == 200 && body is String) {
          final start = body.substring(0, min(body.length, 12288));
          if (RegExp(
            r'<title[^>]*>\s*(Just a moment|Attention Required)',
            caseSensitive: false,
          ).hasMatch(start)) {
            status = 403;
          } else if (probingAccount &&
              (RegExp(
                    r'This page requires you to log on',
                    caseSensitive: false,
                  ).hasMatch(start) ||
                  (RegExp(
                        r'(?:login|sign[-_]?in)',
                        caseSensitive: false,
                      ).hasMatch(uri.path) &&
                      RegExp(
                        r"""<input[^>]+type\s*=\s*["']?password""",
                        caseSensitive: false,
                      ).hasMatch(start)))) {
            status = 401;
          }
        }
        probeResponses!.add(status);
      }
      if (body is String && res.statusCode == HttpStatus.ok) {
        gallery?.received(uri, body);
      }
      return {
        'status': statusForScript,
        'url': uri.toString(),
        'headers': responseHeaders,
        'body': body,
      };
    }
    throw const HttpException('重定向次数过多');
  }

  dynamic _image(Map m) {
    final op = m['function'];
    final src = op == 'emptyImage' ? null : images[m['key']];
    if (op == 'getWidth') return src!.width;
    if (op == 'getHeight') return src!.height;
    if (op == 'fillImageAt' || op == 'fillImageRangeAt') {
      img.compositeImage(
        src!,
        images[m['image']],
        dstX: m['x'],
        dstY: m['y'],
        srcX: m['srcX'],
        srcY: m['srcY'],
        srcW: m['width'],
        srcH: m['height'],
        dstW: m['width'],
        dstH: m['height'],
        blend: img.BlendMode.direct,
      );
      return null;
    }
    final w = m['width'] as int? ?? src?.height ?? 0,
        h = m['height'] as int? ?? src?.width ?? 0;
    if (w <= 0 ||
        h <= 0 ||
        images.fold<int>(0, (sum, i) => sum + i.width * i.height) + w * h >
            64 * 1024 * 1024) {
      throw StateError('图像操作超过内存限制');
    }
    images.add(switch (op) {
      'emptyImage' => img.Image(width: w, height: h),
      'copyRange' => img.copyCrop(
        src!,
        x: m['x'],
        y: m['y'],
        width: w,
        height: h,
      ),
      'copyAndRotate90' => img.copyRotate(src!, angle: 90),
      _ => throw UnsupportedError('Image.$op'),
    });
    return images.length - 1;
  }
}

class _Html {
  _Html(this.doc);
  static final _nthChild = RegExp(
    r':nth-child\(\s*(\d+)\s*\)$',
    caseSensitive: false,
  );
  final Document doc;
  final nodes = <Node>[];
  int? add(Node? n) {
    if (n == null) return null;
    nodes.add(n);
    return nodes.length - 1;
  }

  dynamic access(Map m) {
    final op = m['function'], q = m['query'];
    // package:html 0.15 counts text/comment nodes and uses a zero-based
    // index for numeric :nth-child. CSS counts only element siblings from 1.
    if (q is String && q.endsWith(')') && !q.contains(',')) {
      final nth = _nthChild.firstMatch(q);
      if (nth != null) {
        var selector = q.substring(0, nth.start);
        if (selector.isEmpty || RegExp(r'[\s>+~]$').hasMatch(selector)) {
          selector += '*';
        }
        final candidates = op == 'querySelector' || op == 'querySelectorAll'
            ? doc.querySelectorAll(selector)
            : (nodes[m['key']] as Element).querySelectorAll(selector);
        final index = int.tryParse(nth[1]!) ?? 0;
        final matches = candidates.where((e) {
          final siblings = e.parentNode?.children;
          return siblings != null &&
              index > 0 &&
              index <= siblings.length &&
              identical(siblings[index - 1], e);
        });
        return (op as String).endsWith('All')
            ? matches.map(add).toList()
            : add(matches.firstOrNull);
      }
    }
    switch (op) {
      case 'getElementById':
        return add(doc.getElementById(m['id']));
      case 'querySelector':
        return add(doc.querySelector(q));
      case 'querySelectorAll':
        return doc.querySelectorAll(q).map(add).toList();
    }
    final n = nodes[m['key']];
    if (op == 'getText' || op == 'node_text') return n.text;
    if (op == 'node_type') {
      return {
            1: 'element',
            3: 'text',
            8: 'comment',
            9: 'document',
          }[n.nodeType] ??
          'unknown';
    }
    if (op == 'node_to_element') return n is Element ? m['key'] : null;
    final e = n as Element;
    return switch (op) {
      'getAttributes' => {
        for (final attr in e.attributes.entries)
          attr.key.toString(): attr.value,
      },
      'dom_querySelector' => add(e.querySelector(q)),
      'dom_querySelectorAll' => e.querySelectorAll(q).map(add).toList(),
      'getChildren' => e.children.map(add).toList(),
      'getNodes' => e.nodes.map(add).toList(),
      'getInnerHTML' => e.innerHtml,
      'getParent' => add(e.parent),
      'getClassNames' => e.classes.toList(),
      'getId' => e.id,
      'getLocalName' => e.localName,
      'getPreviousSibling' => add(e.previousElementSibling),
      'getNextSibling' => add(e.nextElementSibling),
      _ => throw UnsupportedError('HTML.$op'),
    };
  }
}

// Files belong to one source identity. Per-cookie atomic replacement prevents
// parallel tasks that receive different cookies from overwriting one another.
class _Cookies {
  _Cookies(this.dir);
  final Directory dir;
  void store(Uri uri, Cookie c) {
    final domain = (c.domain ?? uri.host)
        .replaceFirst(RegExp(r'^\.'), '')
        .toLowerCase();
    if (uri.host != domain && !uri.host.endsWith('.$domain')) return;
    final path =
        c.path ??
        (uri.path.lastIndexOf('/') > 0
            ? uri.path.substring(0, uri.path.lastIndexOf('/'))
            : '/');
    final file = _slot(dir, 'values', jsonEncode([domain, path, c.name]));
    final expires = c.maxAge == null
        ? c.expires
        : DateTime.now().add(Duration(seconds: c.maxAge!));
    _write(file, {
      'domain': domain,
      'hostOnly': c.domain == null,
      'path': path,
      'name': c.name,
      'value': c.value,
      'secure': c.secure,
      'httpOnly': c.httpOnly,
      'expires': expires?.millisecondsSinceEpoch,
      'session': expires == null,
    });
  }

  List<(File, Map)> _match(Uri uri) {
    final d = Directory(p.join(dir.path, 'values'));
    if (!d.existsSync()) return [];
    final out = <(File, Map)>[];
    for (final file in d.listSync().whereType<File>()) {
      if (file.path.endsWith('.tmp')) continue;
      final c = _read(file);
      if (c is! Map) continue;
      final domain = c['domain'];
      if (domain == uri.host ||
          (c['hostOnly'] == false && uri.host.endsWith('.$domain'))) {
        out.add((file, c));
      }
    }
    return out;
  }

  List<Map> forUrl(Uri uri) {
    final path = uri.path.isEmpty ? '/' : uri.path;
    return [
      for (final (_, c) in _match(uri))
        if ((!c['secure'] || uri.scheme == 'https') &&
            (c['expires'] == null ||
                c['expires'] > DateTime.now().millisecondsSinceEpoch) &&
            (path == c['path'] ||
                path.startsWith(
                  c['path'].endsWith('/') ? c['path'] : '${c['path']}/',
                )))
          c,
    ]..sort(
      (a, b) =>
          (b['path'] as String).length.compareTo((a['path'] as String).length),
    );
  }

  void remove(Uri uri) {
    for (final (f, _) in _match(uri)) {
      if (f.existsSync()) f.deleteSync();
    }
  }
}

dynamic _convert(Map m) {
  final t = m['type'], v = m['value'], encode = m['isEncode'] == true;
  final hashes = {'md5': md5, 'sha1': sha1, 'sha256': sha256, 'sha512': sha512};
  if (t == 'utf8') return encode ? utf8.encode(v) : utf8.decode(v);
  if (t == 'gbk') {
    return encode
        ? Uint8List.fromList(const GbkCodec().encode(v))
        : const GbkCodec().decode(v);
  }
  if (t == 'base64') return encode ? base64Encode(v) : base64Decode(v);
  if (hashes.containsKey(t)) {
    return Uint8List.fromList(hashes[t]!.convert(v).bytes);
  }
  if (t == 'hmac') {
    final digest = Hmac(hashes[m['hash']]!, m['key']).convert(v);
    return m['isString'] == true
        ? digest.toString()
        : Uint8List.fromList(digest.bytes);
  }
  final pc.BlockCipher cipher = switch (t) {
    'aes-cbc' => pc.CBCBlockCipher(pc.AESEngine()),
    'aes-ecb' => pc.ECBBlockCipher(pc.AESEngine()),
    'aes-cfb' => pc.CFBBlockCipher(pc.AESEngine(), m['blockSize']),
    'aes-ofb' => pc.OFBBlockCipher(pc.AESEngine(), m['blockSize']),
    _ => throw UnsupportedError('Convert.$t'),
  };
  final key = pc.KeyParameter(m['key']);
  cipher.init(encode, t == 'aes-ecb' ? key : pc.ParametersWithIV(key, m['iv']));
  final out = Uint8List(v.length);
  for (var i = 0; i < out.length; i += cipher.blockSize) {
    cipher.processBlock(v, i, out, i);
  }
  return out;
}
