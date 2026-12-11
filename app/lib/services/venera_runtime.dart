part of 'venera_library.dart';

class _Runtime {
  _Runtime(
    this.root,
    this.source,
    _NetworkSettings settings,
    Directory session,
    bool trackSession,
    Map<String, Object?> taskSettings,
    int generation, {
    required bool allowDisabled,
  }) : host = _Host(
         session,
         _profileLocation(root, source),
         settings,
         trackSession,
         taskSettings,
         () {
           if (_accountGeneration(root, source, allowDisabled: allowDisabled) !=
               generation) {
             throw StateError('图源账号状态已改变');
           }
         },
         gallery: source.isEhGallery ? _GalleryDocuments() : null,
         source: source,
       );
  final Directory root;
  final VeneraSource source;
  final _Host host;
  bool _hasDailyWork = false;
  late final vm = FlutterQjs(
    timeout: 5000,
    memoryLimit: 96 << 20,
    stackSize: 1 << 20,
    hostPromiseRejectionHandler: (reason) {
      if (host.stopped) return;
      final trace = reason is JSError ? reason.stack : '';
      Diagnostics.log(
        'warning',
        'venera/${source.key}',
        '${host.operation} · JS Promise 拒绝',
        error: reason is JSError && !_privateOperation(host.operation)
            ? reason.message
            : reason.runtimeType,
        stackTrace: trace.isEmpty ? null : StackTrace.fromString(trace),
      );
    },
  );

  Future<String> _script(String url, String version, {String? digest}) async {
    final aliases = url == _sdkUrl ? _sdkAliases : veneraStorageAliases(url);
    final slots = aliases
        .map((alias) => _slot(root, 'scripts', jsonEncode([alias, version])))
        .toList();
    for (final existing in slots.where((f) => f.existsSync())) {
      final bytes = utf8.encode(
        CredentialVault.readText(existing, _fileLabel(existing)),
      );
      if (digest == null || sha256.convert(bytes).toString() == digest) {
        return utf8.decode(bytes);
      }
    }
    Uint8List bytes;
    if (url == _sdkUrl) {
      try {
        bytes = await host.fetchScript(_networkUri(_sdkUrl));
        if (digest != null && sha256.convert(bytes).toString() != digest) {
          throw const FormatException('图源 SDK 完整性验证失败');
        }
      } catch (_) {
        if (host.stopped) rethrow;
        bytes = await host.fetchScript(_networkUri(_sdkRaw));
      }
    } else {
      bytes = await host.fetchScript(_networkUri(veneraFetchUrl(url)));
    }
    if (digest != null && sha256.convert(bytes).toString() != digest) {
      throw const FormatException('图源 SDK 完整性验证失败');
    }
    final result = utf8.decode(bytes);
    final target = slots.first;
    CredentialVault.atomicText(
      target,
      CredentialVault.encrypt(result, _fileLabel(target)),
    );
    return result;
  }

  Future<void> open() async {
    final scripts = await Future.wait([
      _script(_sdkUrl, '2.8.1', digest: _sdkDigest),
      _script(source.scriptUrl, source.version),
    ]);
    if (host.stopped) throw StateError('已取消');
    unawaited(vm.dispatch());
    final bind =
        vm.evaluate('(fn) => {globalThis.sendMessage = fn}') as JSInvokable;
    try {
      bind([host.message]);
    } finally {
      bind.free();
    }
    vm.evaluate('var appVersion = "2.8.1";\n${scripts.first}');
    final name = RegExp(
      r'\bclass\s+([a-zA-Z_$][\w$]*)\s+extends\s+ComicSource\b',
    ).firstMatch(scripts.last)?[1];
    if (name == null) throw const FormatException('未找到 ComicSource 类');
    vm.evaluate(
      'const officialGallery = ${source.isEhGallery}, officialWnacg = ${source.isOfficialWnacg};\n$_bridge\n;void 0;',
    );
    vm.evaluate(
      '(() => {\n${scripts.last}\n;globalThis.__source = new $name();})(); void 0;',
      name: source.scriptUrl,
    );
    final key = vm.evaluate('__source.key');
    if (key != source.key) {
      throw FormatException('图源 key 与目录不一致 ($key / ${source.key})');
    }
    vm.evaluate('ComicSource.sources[__source.key]=__source; void 0;');
    _hasDailyWork =
        vm.evaluate(
          'installDailyTasks(__source, ${jsonEncode(host.operation)})',
        ) ==
        true;
  }

  Future<dynamic> call(String op, List args) async {
    final json = await vm.evaluate(
      'runSource(${jsonEncode(op)},${jsonEncode(args)}).then(JSON.stringify)',
    );
    return json == null ? null : jsonDecode(json);
  }

  Future<void> finishDailyWork() async {
    if (_hasDailyWork && !host.stopped) await vm.evaluate('dailyWork');
  }

  Future<List<String>> download(
    String id,
    String? chapter,
    List<String> chapters,
    Directory dir,
    int concurrency,
    void Function(int, int) progress,
    void Function(int)? onChunk,
  ) async {
    await dir.create(recursive: true);
    _atomic(File(p.join(dir.path, sourceCacheMarker)), [1]);
    final selection = chapters.isEmpty ? [chapter] : chapters;
    final files = <String>[];
    for (var index = 0; index < selection.length; index++) {
      host.checkSession();
      // Some scripts prepare per-chapter state in loadPages for their image hook.
      host.onDownloadChunk = null;
      final current = selection[index];
      final urls = (await call('pages', [id, current]) as List).cast<String>();
      if (urls.isEmpty) throw StateError('图源返回空章节');
      host.onDownloadChunk = onChunk;
      final offset = files.length;
      final known = offset + urls.length;
      final remainingChapters = selection.length - index - 1;
      final total = remainingChapters == 0
          ? known
          : max(
              known + remainingChapters,
              (known * selection.length / (index + 1)).round(),
            );
      files.addAll(
        await _downloadPages(
          id,
          current,
          urls,
          dir,
          concurrency,
          offset,
          merged: chapters.isNotEmpty,
          onChunk: onChunk,
          progress: (done) => progress(offset + done, total),
        ),
      );
    }
    return files;
  }

  static bool _isTransientDownloadError(Object error) {
    if (error is SocketException ||
        error is HandshakeException ||
        error is TlsException ||
        error is TimeoutException) {
      return true;
    }
    if (error is DioException) {
      if (error.type == DioExceptionType.connectionTimeout ||
          error.type == DioExceptionType.connectionError ||
          error.type == DioExceptionType.receiveTimeout ||
          error.type == DioExceptionType.sendTimeout) {
        return true;
      }
      if (error.type == DioExceptionType.unknown) {
        final inner = error.error;
        return inner is SocketException ||
            inner is HandshakeException ||
            inner is TlsException ||
            inner is TimeoutException;
      }
    }
    return false;
  }

  Future<List<String>> _downloadPages(
    String id,
    String? chapter,
    List<String> urls,
    Directory dir,
    int concurrency,
    int offset, {
    required bool merged,
    required void Function(int)? onChunk,
    required void Function(int) progress,
  }) async {
    final sdkTransport = vm.evaluate(
      'Network.fetchBytes === sdkFetchBytes && globalThis.sendMessage === sdkSendMessage',
    ) == true;
    final plainUrls = sdkTransport &&
        vm.evaluate("typeof __source.comic.onImageLoad !== 'function'") == true;
    final extensionPattern = RegExp(r'^[a-z0-9]{1,5}$');

    String saveImageBytes(dynamic data, int number, String base) {
      if (data is! Uint8List || !isImageMagic(data)) {
        throw FormatException('第 $number 页未返回图片');
      }
      final extension = detectImageExt(data);
      host.checkSession();
      final file = '$base.$extension';
      _atomic(File(file), data);
      return extension;
    }

    Future<String> streamWithRetry(
      String targetUrl,
      int number,
      String base, {
      Map<String, dynamic>? headers,
      int maxAttempts = 3,
    }) async {
      for (var attempt = 1; ; attempt++) {
        try {
          return await host.downloadImage(
            targetUrl,
            number,
            base,
            onChunk,
            headers: headers,
          );
        } catch (error) {
          if (host.stopped ||
              attempt >= maxAttempts ||
              !_isTransientDownloadError(error)) {
            rethrow;
          }
          await host.delay(500 * attempt);
          host.checkSession();
        }
      }
    }

    Future<String> readImage(String url, int number, String base) async {
      if (plainUrls) {
        return streamWithRetry(url, number, base);
      }
      if (sdkTransport) {
        final prepared = await vm.evaluate(
          'readOrPreparePage(${jsonEncode([url, id, chapter])})',
        );
        if (prepared is String) {
          final plan = jsonDecode(prepared) as Map<String, dynamic>;
          final targetUrl = plan['url'] as String;
          final headers = (plan['headers'] as Map?)?.cast<String, dynamic>();
          final recoveryToken = (plan['recoveryToken'] as num?)?.toInt();
          var consumed = false;
          try {
            try {
              return await streamWithRetry(
                targetUrl,
                number,
                base,
                headers: headers,
                maxAttempts: recoveryToken == null ? 3 : 1,
              );
            } catch (firstError) {
              if (host.stopped || recoveryToken == null) rethrow;
              consumed = true;
              final recovered = await vm.evaluate(
                'recoverPage($recoveryToken, ${jsonEncode(url)})',
              );
              if (recovered == null) rethrow;
              if (recovered is String) {
                final fallback = jsonDecode(recovered) as Map<String, dynamic>;
                return await streamWithRetry(
                  fallback['url'] as String,
                  number,
                  base,
                  headers: (fallback['headers'] as Map?)?.cast<String, dynamic>(),
                );
              }
              return saveImageBytes(recovered, number, base);
            }
          } finally {
            if (recoveryToken != null && !consumed && !host.stopped) {
              try {
                vm.evaluate('dropRecovery($recoveryToken)');
              } catch (_) {}
            }
          }
        }
        return saveImageBytes(prepared, number, base);
      }
      final data = await vm.evaluate(
        'readPage(${jsonEncode([url, id, chapter])})',
      );
      return saveImageBytes(data, number, base);
    }

    Future<String> retrieve(int i) async {
      if (host.stopped) throw StateError('已取消');
      // Match the URL as well as the index in case the chapter changed after a pause.
      final number = offset + i + 1;
      final url = urls[i];
      final identity = merged ? jsonEncode([chapter, url]) : url;
      final prefix =
          '${number.toString().padLeft(6, '0')}-${_hash(identity).substring(0, 16)}';
      final base = p.join(dir.path, prefix);
      final marker = File('$base.json');
      final ext = _read(marker);
      if (ext is String &&
          extensionPattern.hasMatch(ext) &&
          File('$base.$ext').existsSync()) {
        return '$base.$ext';
      }
      final extension = await readImage(url, number, base);
      host.checkSession();
      _write(marker, extension);
      return '$base.$extension';
    }

    final files = List<String>.filled(urls.length, '');
    var next = 0, done = 0;
    var failed = false;
    Future<void> worker() async {
      try {
        while (!failed && next < urls.length) {
          final index = next++;
          files[index] = await retrieve(index);
          progress(++done);
        }
      } catch (_) {
        failed = true;
        rethrow;
      }
    }

    progress(0);
    final workers = sdkTransport ? min(concurrency, urls.length) : 1;
    await Future.wait(List.generate(workers, (_) => worker()));
    return files;
  }

  Future<Map<String, dynamic>?> estimateSize(
    String id,
    String? chapter,
    List<String> chapters,
  ) async {
    final plan =
        await call('sizePlan', [id, chapter, chapters]) as Map<String, dynamic>?;
    if (plan == null || host.stopped) return null;
    final exactBytes = (plan['exactBytes'] as num?)?.toInt();
    if (exactBytes != null && exactBytes > 0) {
      final count = (plan['pageCount'] as num?)?.toInt();
      return {
        'bytes': exactBytes,
        'exact': true,
        'pageCount': count != null && count > 0 ? count : null,
        'exactPageCount': plan['exactPageCount'] == true,
        'sampledPages': 0,
      };
    }
    final totalPages = (plan['totalPages'] as num?)?.toInt() ?? 0;
    final allPagesSampled = plan['allPagesSampled'] == true;
    final exactPageCount = plan['exactPageCount'] == true;
    final samples = (plan['samples'] as List? ?? const [])
        .whereType<Map>()
        .toList();
    if (totalPages <= 0 || samples.isEmpty) return null;

    final measured = <int>[];
    var next = 0;
    Future<void> worker() async {
      while (!host.stopped && next < samples.length) {
        final sample = samples[next++];
        final url = sample['url'] as String?;
        if (url == null || url.isEmpty) continue;
        final headers = (sample['headers'] as Map?)?.cast<String, dynamic>();
        final size = await host.probeImageSize(url, headers: headers);
        host.onCountProgress?.call();
        if (size != null && size > 0) {
          measured.add(size);
        }
      }
    }

    final concurrency = min(3, samples.length);
    await Future.wait(List.generate(concurrency, (_) => worker()));
    if (host.stopped || measured.isEmpty) return null;
    final sum = measured.fold<int>(0, (a, b) => a + b);
    final exact = allPagesSampled && measured.length == totalPages;
    final bytes = exact ? sum : (sum * totalPages / measured.length).round();
    if (bytes <= 0) return null;
    return {
      'bytes': bytes,
      'exact': exact,
      'pageCount': totalPages,
      'exactPageCount': exactPageCount,
      'sampledPages': measured.length,
    };
  }

  Future<void> close() async {
    await host.drain();
    vm.port.close();
    vm.close();
  }
}

const _bridge = r'''
const sdkFetchBytes = Network.fetchBytes, sdkSendMessage = globalThis.sendMessage;

// Prime keeps one instance alive. Here search, details and download may each
// run in their own isolate, even concurrently for the same signed-in account.
let dailyWork;
function installDailyTasks(source, operation) {
  const automatic = ['search','favorites','favoriteFolders','details','pages','download','pageCount','archives','archiveUrl'].includes(operation);
  let installed = false;
  let messages;
  const showMessage = UI.showMessage;
  UI.showMessage = message => {
    if (messages) messages.push(settingText(source, message));
    else showMessage(message);
  };
  for (const [name, setting] of [
    ['dailyCheckIn', 'dailyCheckInTask'],
    ['signTask', 'signTask'],
    ['checkEHEvent', 'ehevent'],
  ]) {
    const original = source[name];
    if (typeof original !== 'function' || !source.settings?.[setting]) continue;
    installed = true;
    let attempted = false;
    source[name] = function(...args) {
      const manual = name === 'dailyCheckIn' && args[0] !== true && operation === 'settingAction';
      if (!manual && (!automatic || !this.isLogged || !this.loadSetting(setting))) return;
      if (attempted || !sdkSendMessage({method:'claim_daily'})) {
        if (manual) throw Error('此账号的签到正在进行中');
        return;
      }
      attempted = true;
      if (!manual) messages = [];
      const work = Promise.resolve().then(() => original.apply(this, args));
      dailyWork = work.then(() => {
        for (const message of messages ?? []) sdkSendMessage({method:'daily_notice', message});
      }, () => {
        for (const message of messages ?? []) sdkSendMessage({method:'daily_notice', message});
        if (!manual) sdkSendMessage({method:'daily_failure'});
      }).finally(() => { messages = null; sdkSendMessage({method:'daily_finished'}); });
      return manual ? work : dailyWork;
    };
  }
  return installed;
}

const storedSetting = ComicSource.prototype.loadSetting;
ComicSource.prototype.loadSetting = function(key) {
  // Some catalogs replace a setting definition with the value published by
  // their API during init. An explicit account setting still takes priority.
  const field = this.settings?.[key];
  const fallback = field != null && typeof field === 'object' ? field.default : field;
  return storedSetting.call(this, key) ?? fallback;
};
compute = async (script, ...args) => (0, eval)(script)(...args);

function entries(value) {
  return value instanceof Map ? [...value] : Object.entries(value ?? {});
}

// The SDK constructors copy only their documented fields. A source can
// supply richer metadata directly in its constructor arguments.
const titleFields = ['japaneseTitle','japanese_title','titleJapanese','title_japanese','titleJpn','title_jpn','titleJp','title_jp','titleJa','title_ja'];
const japaneseLocales = ['ja','ja-JP','ja_JP','jp','japanese'];
const chineseLocales = ['zh-Hans','zh_CN','zh-CN','zh','zh-hans','zh-TW','zh_TW','zh-Hant'];
const countFields = ['pageCount','pagesCount','page_count','pages_count','pagecount','num_pages','numPages',
  'filecount','totalPages','total_pages','total_photos','pages'];
const sizeFields = ['fileSize','file_size','filesize','size'];
function preserveBookFields(ctor) {
  return new Proxy(ctor, {construct(target, args, newTarget) {
    const book = Reflect.construct(target, args, newTarget);
    const extra = args[0];
    for (const key of ['authors','author','artists','artist','uploader','rating','tagStyles','tagNames',
                       'titles','altTitles',...titleFields,...countFields,...sizeFields]) {
      if (book[key] == null && extra?.[key] != null) book[key] = extra[key];
    }
    return book;
  }});
}
Comic = preserveBookFields(Comic);
ComicDetails = preserveBookFields(ComicDetails);

function titleText(value) {
  return typeof value === 'string' ? value.trim() : '';
}
function localizedTitle(titles, languages) {
  for (const set of Array.isArray(titles) ? titles : [titles]) {
    if (set == null || typeof set !== 'object') continue;
    for (const language of languages) {
      const title = titleText(set[language]);
      if (title) return title;
    }
  }
  return '';
}
function defaultTitle(book, id) {
  return titleText(book.title) || localizedTitle(book.title,['en','english','pretty','ja','japanese']) || String(id);
}
function positiveCount(value) {
  if (typeof value === 'string' && /^(?:\d+|\d{1,3}(?:,\d{3})+)$/.test(value.trim())) {
    value = value.trim().replace(/,/g,'');
  } else if (typeof value !== 'number') return null;
  const count = Number(value);
  return Number.isSafeInteger(count) && count > 0 ? count : null;
}
function labeledPageCount(book) {
  // Some sources (e.g. LANraragi) expose the count as a metadata tag or
  // a labeled field in the summary. Ignore prose, chapter totals and views.
  const label = /^(?:pages|page\s*count|[总總]?页数|[总總]?頁數)$/i;
  if (book.tags && !Array.isArray(book.tags)) {
    for (const [name,value] of entries(book.tags)) {
      if (!label.test(name)) continue;
      const field = Array.isArray(value) && value.length === 1 ? value[0] : value;
      const count = positiveCount(typeof field === 'string'
        ? field.trim().replace(/\s*(?:pages?|頁|页|張|张|P)$/i,'') : field);
      if (count != null) return count;
    }
  }
  if (typeof book.description === 'string') {
    const match = /(?:^|[|\n])\s*(?:pages|page\s*count|[总總]?页数|[总總]?頁數)\s*[:：]\s*([\d,]+)\s*(?:页|頁|pages?)?\s*(?=[|\n]|$)/i.exec(book.description);
    if (match) return positiveCount(match[1]);
  }
  return null;
}
function parseHumanSize(value) {
  if (typeof value === 'number') {
    return Number.isSafeInteger(value) && value > 0 ? value : null;
  }
  if (typeof value !== 'string') return null;
  const text = value.trim();
  if (/^\d+$/.test(text)) {
    const n = Number(text);
    return Number.isSafeInteger(n) && n > 0 ? n : null;
  }
  const match = /([\d,]+(?:\.\d+)?)\s*(Ti?B|Gi?B|Mi?B|Ki?B|B)\b/i.exec(text);
  if (!match) return null;
  const num = Number(match[1].replace(/,/g, ''));
  if (!Number.isFinite(num) || num <= 0) return null;
  const unit = match[2].toLowerCase();
  const mult = unit === 'b' ? 1
    : (unit === 'kb' || unit === 'kib') ? 1024
    : (unit === 'mb' || unit === 'mib') ? 1024 * 1024
    : (unit === 'gb' || unit === 'gib') ? 1024 * 1024 * 1024
    : (unit === 'tb' || unit === 'tib') ? 1024 * 1024 * 1024 * 1024 : 0;
  const bytes = Math.round(num * mult);
  return Number.isSafeInteger(bytes) && bytes > 0 ? bytes : null;
}
function labeledFileSize(book) {
  const label = /^(?:file\s*size|size|大小|体积|體積|文件大小|檔案大小)$/i;
  if (book.tags && !Array.isArray(book.tags)) {
    for (const [name,value] of entries(book.tags)) {
      if (!label.test(name)) continue;
      const field = Array.isArray(value) && value.length === 1 ? value[0] : value;
      const size = parseHumanSize(field);
      if (size != null) return size;
    }
  }
  if (typeof book.description === 'string') {
    const match = /(?:^|[|\n])\s*(?:file\s*size|size|大小|体积|體積|文件大小|檔案大小)\s*[:：]\s*([\d,]+(?:\.\d+)?\s*(?:Ti?B|Gi?B|Mi?B|Ki?B|B))\s*(?=[|\n]|$)/i.exec(book.description);
    if (match) return parseHumanSize(match[1]);
  }
  return null;
}
function bookMetadata(book, page = {}, detail = false) {
  const clean = v => typeof v === 'string' ? v.trim() : '';
  const strings = v => (Array.isArray(v) ? v : [v]).map(x => clean(x?.name ?? x)).filter(Boolean);
  const tags = new Set(), authors = new Set(strings(book.authors ?? book.author ?? book.artists ?? book.artist));
  const tagStyles = {}, tagNames = {};
  const translations = __source.translation ?? {};
  const names = chineseLocales.map(locale=>translations[locale]).filter(Boolean);
  const translated = key => names.map(v=>clean(v[key])).find(v=>v && v!==key);
  function tag(v, group = '') {
    const nameField = v?.name ?? v?.text ?? v?.label ?? v;
    const localized = localizedTitle(nameField,chineseLocales);
    const name = clean(nameField) || localizedTitle(nameField,['en','ja']) || localized;
    if (!name) return;
    const namespace = clean(v?.namespace ?? group);
    const label = namespace && !name.toLowerCase().startsWith(namespace.toLowerCase()+':') ? namespace+':'+name : name;
    tags.add(label);
    const split = label.indexOf(':');
    const prefix = split > 0 ? label.slice(0,split) : '';
    const leaf = split > 0 ? label.slice(split+1) : label;
    const exact = clean(book.tagNames?.[label]) || translated(label);
    const leafName = localized || clean(book.tagNames?.[leaf]) || translated(leaf);
    if (exact && exact !== label) tagNames[label] = exact;
    else if (leafName && leafName !== leaf) {
      const ns = translated(prefix) || (/^(tags?|标签|標籤)$/i.test(prefix) ? '' : prefix);
      tagNames[label] = ns ? ns+':'+leafName : leafName;
    }
    const style = v?.style ?? v;
    if (style && typeof style === 'object' && ['color','background','vote'].some(k => typeof style[k]==='string')) {
      tagStyles[label] = {color:clean(style.color)||null, background:clean(style.background)||null, vote:clean(style.vote)||null};
    }
  }
  if (Array.isArray(book.tags)) {
    for (const v of book.tags) tag(v);
  } else {
    for (const [ns, values] of entries(book.tags)) for (const v of Array.isArray(values) ? values : [values]) tag(v, ns);
  }
  for (const v of page.tags ?? []) tag(v);
  for (const [key,style] of entries(book.tagStyles)) if (style && typeof style === 'object') {
    tagStyles[key] = {color:clean(style.color)||null, background:clean(style.background)||null, vote:clean(style.vote)||null};
  }
  const stars = book.stars ?? book.rating;
  const n = typeof stars === 'number' || clean(stars) ? Number(stars) : NaN;
  const japanese = titleFields.map(k => clean(book[k])).find(Boolean) ||
    localizedTitle(book.title, japaneseLocales) || localizedTitle(book.titles,japaneseLocales) ||
    localizedTitle(book.altTitles,japaneseLocales);
  const counts = [page.pageCount,...countFields.map(k=>book[k]),book.maxPage];
  const sizes = [page.fileSize,...sizeFields.map(k=>book[k])];
  return {
    japaneseTitle:clean(page.japaneseTitle)||japanese||null,
    pageCount:counts.map(positiveCount).find(v=>v!=null) ?? labeledPageCount(book),
    fileSize:sizes.map(parseHumanSize).find(v=>v!=null) ?? labeledFileSize(book),
    cover:clean(book.cover)||page.cover||null, subtitle:clean(book.subtitle)||clean(book.subTitle)||page.subtitle||null,
    authors:[...authors], uploader:clean(book.uploader)||page.uploader||null,
    rating:page.rating ?? (Number.isFinite(n) && n>=0 && n<=5 ? n : null),
    tags:[...tags], tagNames, tagStyles:{...tagStyles,...page.tagStyles},
    thumbnailHook:typeof __source.comic?.onThumbnailLoad==='function' || Network.fetchBytes !== sdkFetchBytes,
  };
}

const qualityNames = new Set(['imagequality','quality','imageresolution','resolution',
  'picturequality','画像解像度','画質','图片质量','图片画质','图片分辨率','画质','分辨率',
  '圖片品質','圖片質量','畫質','解析度']);

function isQuality(key, field) {
  return field.type === 'select' && [key,field.title,field.originalTitle].some(name =>
    qualityNames.has(String(name).toLowerCase().replace(/[\s_-]/g,'')));
}

function settingText(source, value) {
  const text = String(value ?? '');
  for (const locale of chineseLocales) {
    const translated = source.translation?.[locale]?.[text];
    if (typeof translated === 'string' && translated.length) return translated;
  }
  return text;
}

function settingsFor(source) {
  const settings = {};
  for (const [key, field] of entries(source.settings)) {
    if (!field || typeof field !== 'object') continue;
    const title = settingText(source, field.title || key);
    if (field.type === 'callback' && typeof field.callback === 'function') {
      settings[key] = {title, type:'callback', buttonText:settingText(source,field.buttonText || title)};
      continue;
    }
    if (!['input', 'switch', 'select'].includes(field.type)) continue;
    const seen = new Set();
    const options = [];
    for (const option of field.options ?? []) {
      const value = typeof option === 'object' && option !== null ? option.value : option;
      if (!['string','number','boolean'].includes(typeof value) || seen.has(value)) continue;
      seen.add(value);
      options.push({value, text:settingText(source,option?.text ?? option?.title ?? value)});
    }
    if (isQuality(key,field) && options.length < 2) continue;
    let value = source.loadSetting(key);
    if (field.type === 'select' && !seen.has(value)) {
      value = seen.has(field.default) ? field.default : options[0]?.value;
    }
    settings[key] = {title, originalTitle:field.title, type:field.type, value:value ?? (field.type === 'input' ? '' : value), options,
      ...(field.type === 'input' && typeof field.validator === 'string' ? {validator:field.validator} : {})};
  }
  return settings;
}

function qualityField(settings) {
  for (const [key,field] of Object.entries(settings)) {
    if (isQuality(key,field)) return {key,...field};
  }
  return null;
}

function sourceSettings(settings, quality = qualityField(settings)) {
  if (quality) delete settings[quality.key];
  return settings;
}

async function runSettingAction(source, key) {
  const field = source.settings?.[key];
  if (field?.type !== 'callback' || typeof field.callback !== 'function') throw Error('图源未提供该操作');
  const dialogs = [];
  const translate = text => settingText(source,text);
  UI.showMessage = text => sdkSendMessage({method:'UI',function:'showMessage',message:translate(text)});
  UI.showDialog = (title, content, actions = []) => {
    const work = (async () => {
      const index = await sdkSendMessage({method:'setting_dialog',title:translate(title),content:translate(content),
        actions:actions.map(a => ({text:translate(a.text),style:String(a.style ?? 'text')}))});
      if (Number.isInteger(index) && index >= 0 && index < actions.length) await actions[index].callback?.();
    })();
    dialogs.push(work);
    work.catch(() => {}); // The callback may return void. The owner awaits it below.
    return work;
  };
  // Some settings launch Network.get(...).then(...) and return void. Keep
  // their network continuations alive, including follow-up requests/dialogs.
  const network = new Set();
  for (const name of ['get','post','put','patch','delete','fetchBytes','sendRequest']) {
    const original = Network[name];
    Network[name] = function(...args) {
      const request = Promise.resolve(original.apply(this,args));
      network.add(request);
      const settled = () => network.delete(request);
      request.then(settled,settled);
      return request;
    };
  }
  await field.callback();
  while (dialogs.length || network.size) {
    await Promise.all([...dialogs.splice(0),Promise.allSettled([...network])]);
  }
  return true;
}

function capabilities(s) {
  const comic = s.comic, account = s.account, f = s.favorites;
  const web = !!account?.loginWithWebview?.url && typeof account.loginWithWebview.checkStatus === 'function';
  const settings = settingsFor(s);
  const quality = qualityField(settings);
  const form = !!(account?.login || account?.loginWithCookies?.validate);
  return {
    id: typeof comic?.loadInfo === 'function',
    link: typeof comic?.link?.linkToId === 'function',
    search: !!(s.search?.load || s.search?.loadNext),
    tagSuggestions: !!(s.search?.load || s.search?.loadNext) && s.search.enableTagsSuggestions === true,
    archives: typeof comic?.archive?.getArchives === 'function' && typeof comic.archive.getDownloadUrl === 'function',
    favorites: !!(f?.loadComics || f?.loadNext),
    publicFavoriteFolders: f?.publicFolders === true && !!f?.loadFolders,
    folders: !!(f?.multiFolder && f?.loadFolders),
    login: form || web, formLogin: form,
    webLogin: web, loggedIn: s.isLogged, settings: Object.keys(sourceSettings(settings, quality)).length !== 0, quality,
  };
}

async function bookPage(key, page, byNumber, byCursor) {
  let result, hasMore;
  if (byNumber) {
    result = await byNumber(page);
    hasMore = result?.maxPage == null ? !!result?.comics?.length : page < Number(result.maxPage);
  } else if (byCursor) {
    const slot = n => JSON.stringify([...key, n]);
    const cursor = page === 1 ? null : sendMessage({method:'cursor', key:slot(page)});
    if (page > 1 && cursor == null) return {books:[], hasMore:false};
    result = await byCursor(cursor);
    const next = result?.next;
    hasMore = next != null && next !== '' && next !== cursor;
    sendMessage({method:'cursor_save', key:slot(page+1), data:hasMore ? next : null});
  } else {
    throw Error('图源未提供此列表');
  }
  const rows = (result?.comics ?? []).filter(b => b?.id != null);
  const extra = officialGallery && rows.length ? await sdkSendMessage({method:'gallery_previews', ids:rows.map(b=>String(b.id)),
    tags:Object.fromEntries(rows.map(b=>[String(b.id),bookMetadata(b).tags]))}) : {};
  const books = rows.map(b => [String(b.id),defaultTitle(b,b.id),bookMetadata(b,extra[b.id] ?? {})]);
  return {books, hasMore};
}

function searchOptions(search) {
  return (search?.optionList ?? []).map(field => {
    if (field.type === 'multi-select') return JSON.stringify(field.default ?? []);
    return field.default ?? String(field.options?.[0] ?? '').split('-')[0];
  });
}
function searchBooks(search, query, page) {
  const options = searchOptions(search);
  return bookPage(['search',query,options],page,
    search?.load && (n => search.load(query,options,n)),
    search?.loadNext && (cursor => search.loadNext(query,options,cursor)));
}

function favoritesPage(f, folder, page) {
  return bookPage(['favorites',folder],page,
    f?.loadComics && (n => f.loadComics(n,folder)),
    f?.loadNext && (cursor => f.loadNext(cursor,folder)));
}

async function signedInAction(s, action) {
  if (s.favorites?.publicFolders !== true && s.account && !s.isLogged) throw Error('请先登录当前图源的账号');
  try {
    return await action();
  } catch (error) {
    if (!String(error).includes('Login expired')) throw error;
    const saved = s.loadData('account');
    if (s.account?.login && Array.isArray(saved)) {
      await sdkSendMessage({method:'renewing_login',active:true});
      try {
        if (await s.account.login(...saved) === false) throw Error();
      } catch (_) {
        sendMessage({method:'signed_out'});
        throw Error('图源登录已失效，请重新登录');
      } finally {
        await sdkSendMessage({method:'renewing_login',active:false});
      }
      return action();
    }
    sendMessage({method:'signed_out'});
    throw error;
  }
}

async function bookDetails(comic, input, linkHost, countOnly = false) {
  let id = input;
  if (linkHost != null) {
    if (!comic.link?.linkToId) throw Error('此图源不支持作品链接');
    const domains = comic.link.domains;
    if (Array.isArray(domains) && domains.length && !domains.some(domain => {
      domain = String(domain).toLowerCase().replace(/^\*\./,'');
      return linkHost === domain || linkHost.endsWith('.'+domain);
    })) throw Error('链接域名不属于当前图源');
    id = await comic.link.linkToId(input);
  }
  if (id == null || id === '') throw Error('图源无法识别此作品');
  const book = await comic.loadInfo(id);
  const chapters = [];
  for (const [key, value] of entries(book.chapters)) {
    if (value && typeof value === 'object') {
      for (const [chapterId, title] of entries(value)) {
        chapters.push([String(chapterId), key + ' / ' + title]);
      }
    } else {
      chapters.push([String(key), String(value)]);
    }
  }
  let page;
  if (officialGallery) {
    if (countOnly) {
      const doc = sdkSendMessage({method:'gallery_detail',id});
      page = {pageCount:doc?.maxPage, fileSize:doc?.fileSize};
    } else {
      page = (await sdkSendMessage({method:'gallery_previews',ids:[String(id)],details:true,
        tags:{[String(id)]:bookMetadata(book).tags}}))[id];
    }
  }
  const encounter = officialGallery && !countOnly && __source.isLogged && __source.loadSetting('hvevent')
    ? page?.encounterUrl : null;
  return [String(id), defaultTitle(book,id), chapters, bookMetadata(book, page ?? {}, true), encounter ?? null];
}

async function chapterPageCount(comic,id,chapter) {
  if (typeof comic?.loadEp !== 'function') return null;
  const images = (await comic.loadEp(id,chapter))?.images;
  return Array.isArray(images) && images.length && images.every(image=>typeof image === 'string' && image.trim())
    ? images.length : null;
}

async function galleryPageCount(comic,id,includeChapters,chapterId,chapterIds) {
  let ids = chapterIds?.length ? chapterIds : chapterId != null ? [chapterId] : null;
  if (!ids) {
    if (typeof comic?.loadInfo !== 'function') return includeChapters ? chapterPageCount(comic,id,null) : null;
    const [, , chapters, metadata] = await bookDetails(comic,id,null,true);
    if (metadata.pageCount != null) return metadata.pageCount;
    if (!includeChapters || typeof comic.loadEp !== 'function') return null;
    ids = chapters.length ? [...new Set(chapters.map(c=>c[0]))] : [null];
  }
  let total = 0;
  // Reader hooks may share session state. Use the source's reading order and
  // return no total if even one chapter couldn't supply a complete manifest.
  for (const chapter of ids) {
    const count = await chapterPageCount(comic,id,chapter);
    if (count == null) return null;
    total += count;
    sdkSendMessage({method:'count_progress'});
  }
  return total;
}

async function prepareProbeTarget(comic, id, chapter, url) {
  if (typeof comic?.onImageLoad !== 'function') {
    return {url: String(url), headers: {}};
  }
  const config = await withImageHookLock(async () =>
    (await comic.onImageLoad(url, id, chapter)) ?? {}
  );
  const method = (config.method ?? 'GET').toUpperCase();
  if (method !== 'GET' || config.data != null || config.onResponse) {
    return null;
  }
  return {url: String(config.url ?? url), headers: config.headers ?? {}};
}

async function sizePlan(comic, id, chapterId, chapterIds) {
  let ids = chapterIds?.length ? chapterIds : chapterId != null ? [chapterId] : null;
  let knownPageCount = null;
  if (!ids) {
    if (typeof comic?.loadInfo === 'function') {
      const [, , chapters, metadata] = await bookDetails(comic, id, null, true);
      if (metadata.fileSize != null) {
        return {
          exactBytes: metadata.fileSize,
          pageCount: metadata.pageCount,
          exactPageCount: metadata.pageCount != null,
        };
      }
      knownPageCount = metadata.pageCount;
      ids = chapters.length ? [...new Set(chapters.map(c => c[0]))] : [null];
    } else {
      ids = [null];
    }
  }
  if (typeof comic?.loadEp !== 'function') return null;

  const maxChaptersToScan = 6;
  let chaptersToScan = ids;
  let allChaptersLoaded = true;
  if (ids.length > maxChaptersToScan) {
    allChaptersLoaded = false;
    chaptersToScan = [...new Set([ids[0], ids[ids.length >> 1], ids[ids.length - 1]])];
  }

  const pageEntries = [];
  for (const ch of chaptersToScan) {
    const images = (await comic.loadEp(id, ch))?.images;
    if (!Array.isArray(images) || !images.length) continue;
    for (const img of images) {
      if (typeof img === 'string' && img.trim()) {
        pageEntries.push({chapter: ch, url: img.trim()});
      }
    }
    sdkSendMessage({method: 'count_progress'});
  }
  if (!pageEntries.length) return null;

  const totalPages = allChaptersLoaded
    ? pageEntries.length
    : (knownPageCount ?? Math.max(pageEntries.length, Math.round(pageEntries.length * ids.length / chaptersToScan.length)));
  const exactPageCount = allChaptersLoaded || knownPageCount != null;

  const maxSamples = 5;
  let picked;
  let allPagesSampled = false;
  if (allChaptersLoaded && pageEntries.length <= maxSamples) {
    picked = pageEntries;
    allPagesSampled = true;
  } else {
    const n = pageEntries.length;
    const indices = new Set([
      0,
      Math.floor((n - 1) / 4),
      Math.floor((n - 1) / 2),
      Math.floor(((n - 1) * 3) / 4),
      n - 1,
    ]);
    picked = [...indices].map(i => pageEntries[i]);
  }

  const samples = [];
  for (const entry of picked) {
    try {
      const target = await prepareProbeTarget(comic, id, entry.chapter, entry.url);
      if (target && /^https?:\/\//i.test(target.url)) {
        samples.push(target);
      }
    } catch (_) {
      // Skip individual hook failures so remaining samples can still estimate size.
    }
  }
  if (!samples.length) return null;
  return {totalPages, allPagesSampled, exactPageCount, samples};
}

async function probeSource(source, accountOnly) {
  const search = source.search, f = source.favorites, account = source.account;
  sdkSendMessage({method:'probe_begin',account:accountOnly});
  const responses = () => sdkSendMessage({method:'probe_responses'});
  const outcome = valid => {
    const codes = responses();
    if (accountOnly && codes.includes(401)) return 'signedOut';
    if (codes.some(n=>n>=400)) return accountOnly ? 'inconclusive' : 'unavailable';
    if (accountOnly && !sdkSendMessage({method:'probe_authenticated'})) return 'inconclusive';
    return valid && codes.some(n=>n>=200 && n<300) ? 'available' : 'inconclusive';
  };
  try {
    if (accountOnly) {
      if (!account) return 'unsupported';
      if (!source.isLogged) return 'signedOut';
      let folder = null;
      if (f?.multiFolder && f.loadFolders) {
        const list = (await f.loadFolders(null))?.folders;
        const valid = list != null && typeof list === 'object';
        if (responses().length) return outcome(valid);
        if (valid) folder = entries(list)[0]?.[0] ?? null;
      }
      if (f?.loadComics || f?.loadNext) {
        const result = f.loadComics ? await f.loadComics(1,folder) : await f.loadNext(null,folder);
        return outcome(Array.isArray(result?.comics));
      }
      const web = account.loginWithWebview;
      if (web?.url && typeof web.checkStatus === 'function') {
        const page = await sdkSendMessage({method:'probe_page',url:web.url});
        if (outcome(true) !== 'available') return outcome(false);
        return await web.checkStatus(page.url,page.title) ? 'available' : 'inconclusive';
      }
      return 'unsupported';
    }
    if (search?.load || search?.loadNext) {
      const options = searchOptions(search);
      const page = search.load ? await search.load('a',options,1) : await search.loadNext('a',options,null);
      return outcome(Array.isArray(page?.comics));
    }
    const first = source.explore?.find(p=>p.load || p.loadNext);
    if (first) {
      const result = first.load ? await first.load(1) : await first.loadNext(null);
      return outcome(!!result && typeof result === 'object');
    }
    let url = source.baseUrl;
    if (typeof url !== 'string' || !/^https?:[/][/]/i.test(url)) {
      const domain = source.comic?.link?.domains?.find(d=>typeof d==='string' && /^[A-Za-z0-9.-]+$/.test(d));
      if (!domain) return 'unsupported';
      url = 'https://'+domain+'/';
    }
    await sdkSendMessage({method:'probe_page',url});
    return outcome(true);
  } catch (error) {
    if (officialGallery && !accountOnly && /permission to access this page|访问权限/i.test(String(error)) &&
        source.loadSetting('domain') === 'exhentai.org' && responses().includes(200)) {
      return source.isLogged ? 'inconclusive' : 'signedOut';
    }
    if (accountOnly && (/login expired|not logged in|未登录|登入已過期/i.test(String(error)) || responses().includes(401))) return 'signedOut';
    return accountOnly ? 'inconclusive' : 'unavailable';
  }
}

async function runSource(operation, args) {
  const source = __source;
  const account = source.account;
  const web = account?.loginWithWebview;
  if (operation === 'capabilities') return capabilities(source);
  if (operation === 'fields') return account?.login ? ['账号','密码'] : (account?.loginWithCookies?.fields ?? []);
  const wnSession = officialWnacg && !!web;
  const wnLogin = wnSession && ['webUrl','webFields','browserLogin','webLogin','probeAccount'].includes(operation);
  if (wnLogin && Number(source.loadSetting('domainSelection') ?? 0) !== 0) await source.init?.();
  if (operation === 'webUrl') return web?.url;
  if (operation === 'webFields') return {
    url:web?.url, fields:wnSession ? ['Cookie'] : (account?.loginWithCookies?.validate ? account.loginWithCookies.fields : null),
  };
  if (operation === 'settings') return settingsFor(source);
  if (operation === 'sourceSettings') {
    await source.prepareSettings?.();
    return sourceSettings(settingsFor(source));
  }
  if (operation === 'settingAction') {
    if (!source.settings?.[args[0]]?.skipInit) await source.init?.();
    return runSettingAction(source,args[0]);
  }
  if (operation === 'formatSearchTag') {
    const [namespace, tag] = args;
    const search = source.search;
    if (search?.enableTagsSuggestions !== true) throw Error('图源未启用标签联想');
    if (typeof search.onTagSuggestionSelected === 'function') {
      const result = await search.onTagSuggestionSelected(namespace, tag);
      if (typeof result !== 'string' || !result.trim()) throw Error('图源返回了无效的标签');
      return result;
    }
    const text = tag.includes(' ') ? "'" + tag + "'" : tag;
    return namespace ? namespace + ':' + text : text;
  }
  if (operation === 'logout') {
    await account?.logout?.();
    return true;
  }

  if (!wnLogin) await source.init?.();
  switch (operation) {
    case 'probeSource': return probeSource(source,false);
    case 'probeAccount':
      if (wnSession) {
        if (!source.isLogged) return 'signedOut';
        try {
          return await sdkSendMessage({method:'wnacg_session',url:source.baseUrl}) ? 'available' : 'signedOut';
        } catch (_) { return 'inconclusive'; }
      }
      return probeSource(source,true);
    case 'login':
      if (account?.login) {
        if (args.length !== 2 || await account.login(...args) === false) throw Error('图源未接受登录信息');
        source.saveData('account', args);
      } else if (account?.loginWithCookies?.validate) {
        if (args.length !== account.loginWithCookies.fields.length || !await account.loginWithCookies.validate(args))
          throw Error('图源未接受登录信息');
      } else {
        throw Error('图源没有提供表单登录');
      }
      sendMessage({method:'signed_in'});
      return true;
    case 'browserLogin': {
      const page = args[0];
      await sendMessage({method:'browser_page',loginUrl:web.url,page});
      const signedIn = wnSession
        ? await sdkSendMessage({method:'wnacg_session',url:web.url,page})
        : await web.checkStatus(page.url, page.title);
      if (!signedIn) return false;
      await web.onLoginSuccess?.();
      if (source.loadData('account') == null) source.saveData('account', 'ok');
      sendMessage({method:'signed_in'});
      return true;
    }
    case 'webLogin': {
      if (wnSession) {
        if (!await sdkSendMessage({method:'wnacg_session',url:web.url,expectedOrigin:args[1] ?? null,cookie:args[0].Cookie}))
          throw Error('站点未确认登录状态');
        await web.onLoginSuccess?.();
        source.saveData('account','ok');
        sendMessage({method:'signed_in'});
        return true;
      }
      const loginUrl = web?.url;
      if (loginUrl != null || args[1] != null) {
        await sdkSendMessage({method:'web_login_origin',url:loginUrl,expectedOrigin:args[1] ?? null});
      }
      const form = account?.loginWithCookies;
      if (form?.validate && form.fields?.length) {
        if (!await form.validate(form.fields.map(name => args[0][name] ?? '')))
          throw Error('图源未接受登录信息');
        sendMessage({method:'signed_in'});
        return true;
      }
      // The host only installs the session explicitly entered for this origin.
      const target = await sendMessage({method:'import_web_session',url:loginUrl,values:args[0]});
      if (target.probe) {
        if (!await web.checkStatus(target.url,target.title)) throw Error('站点未确认登录状态');
      }
      await web.onLoginSuccess?.();
      sendMessage({method:'signed_in'});
      // Authenticated probes run inside the unpublished candidate session.
      if (!target.probe) await source.favorites.loadComics(1,null);
      return true;
    }
    case 'search': return searchBooks(source.search, ...args);
    case 'favoriteFolders':
      return signedInAction(source,async () => entries((await source.favorites.loadFolders(null)).folders)
        .map(([key,title])=>[String(key), String(title)]));
    case 'favorites': return signedInAction(source,() => favoritesPage(source.favorites,...args));
    case 'details': return bookDetails(source.comic, ...args);
    case 'archives': return (await source.comic.archive.getArchives(args[0])).map(a =>
      [String(a.id), String(a.title ?? a.id), String(a.description ?? '')]);
    case 'archiveUrl': return await source.comic.archive.getDownloadUrl(...args);
    case 'pageCount': return galleryPageCount(source.comic,...args);
    case 'sizePlan': return sizePlan(source.comic,...args);
    case 'pages': return (await source.comic.loadEp(...args)).images;
    default: throw Error('未知图源操作');
  }
}

let pendingImageTransform = Promise.resolve();
function transformImage(script, bytes) {
  // The SDK's image handles share one host arena. Network fetches can overlap,
  // but opening a second transform would reset the first one's handles.
  const result = pendingImageTransform.then(() => runImageTransform(script, bytes));
  pendingImageTransform = result.then(() => undefined, () => undefined);
  return result;
}

async function runImageTransform(script, bytes) {
  const key = sendMessage({method: 'image_open', bytes});
  try {
    const transform = Function(script + ';return modifyImage;')();
    const image = await transform(new Image(key));
    return sendMessage({method: 'image_output', key: image.key});
  } finally {
    sendMessage({method: 'image_close'});
  }
}

let pendingImageHook = Promise.resolve();
const pendingRecoveries = new Map();
let nextRecoveryToken = 1;

function dropRecovery(token) {
  pendingRecoveries.delete(token);
}

async function withImageHookLock(fn) {
  const previous = pendingImageHook;
  let release;
  pendingImageHook = new Promise(resolve => { release = resolve; });
  await previous;
  try {
    return await fn();
  } finally {
    release();
  }
}

function canStreamImageConfig(config) {
  const method = (config.method ?? 'GET').toUpperCase();
  return Network.fetchBytes === sdkFetchBytes &&
    globalThis.sendMessage === sdkSendMessage &&
    method === 'GET' &&
    config.data == null &&
    !config.onResponse &&
    !config.modifyImage;
}

function canOverlapImageHook(comic, config) {
  // Undeclared response and recovery hooks may depend on the current page.
  return Network.fetchBytes === sdkFetchBytes &&
    globalThis.sendMessage === sdkSendMessage &&
    (comic.parallelImageDownloads === true ||
      (!config.onResponse && !config.onLoadFailed &&
        (config.method ?? 'GET').toUpperCase() === 'GET'));
}

function unwrapImageBuffer(bytes) {
  if (!ArrayBuffer.isView(bytes)) return bytes;
  if (bytes.byteOffset === 0 && bytes.byteLength === bytes.buffer.byteLength) {
    return bytes.buffer;
  }
  return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
}

async function readOrPreparePage([input, comicId, chapterId]) {
  const comic = __source.comic;
  const previous = pendingImageHook;
  let release;
  pendingImageHook = new Promise(resolve => { release = resolve; });
  await previous;
  let released = false;
  const unlock = () => {
    if (!released) {
      released = true;
      release();
    }
  };
  try {
    const config = await comic.onImageLoad?.(input, comicId, chapterId) ?? {};
    const independent = canOverlapImageHook(comic, config);
    if (independent && canStreamImageConfig(config)) {
      const plan = {
        stream: true,
        url: String(config.url ?? input),
        headers: config.headers ?? {},
      };
      if (typeof config.onLoadFailed === 'function') {
        const token = nextRecoveryToken++;
        pendingRecoveries.set(token, () => config.onLoadFailed());
        plan.recoveryToken = token;
      }
      unlock();
      return JSON.stringify(plan);
    }
    if (independent) unlock();
    return await readConfiguredImage(input, config, released);
  } finally {
    unlock();
  }
}

async function recoverPage(token, input) {
  const fn = pendingRecoveries.get(token);
  pendingRecoveries.delete(token);
  if (typeof fn !== 'function') return null;
  const previous = pendingImageHook;
  let release;
  pendingImageHook = new Promise(resolve => { release = resolve; });
  await previous;
  let released = false;
  const unlock = () => {
    if (!released) {
      released = true;
      release();
    }
  };
  try {
    const config = await fn();
    if (!config) return null;
    if (canStreamImageConfig(config)) {
      const plan = {
        stream: true,
        url: String(config.url ?? input),
        headers: config.headers ?? {},
      };
      unlock();
      return JSON.stringify(plan);
    }
    const method = (config.method ?? 'GET').toUpperCase();
    if (!config.onResponse && method === 'GET' &&
        Network.fetchBytes === sdkFetchBytes &&
        globalThis.sendMessage === sdkSendMessage) {
      unlock();
    }
    return await readConfiguredImage(input, config, released, false);
  } finally {
    unlock();
  }
}

async function readPage([input, comicId, chapterId], thumbnail=false) {
  const comic = __source.comic;
  if (thumbnail) return readConfiguredImage(input, await comic.onThumbnailLoad?.(input) ?? {}, false);

  const previous = pendingImageHook;
  let release;
  pendingImageHook = new Promise(resolve => { release = resolve; });
  await previous;
  let released = false;
  const unlock = () => {
    if (!released) {
      released = true;
      release();
    }
  };
  try {
    const config = await comic.onImageLoad?.(input, comicId, chapterId) ?? {};
    if (canOverlapImageHook(comic, config)) unlock();
    return await readConfiguredImage(input, config, released);
  } finally {
    unlock();
  }
}

async function readConfiguredImage(input, config, lockRecovery=false, allowRecovery=true) {
  for (let attempt = 0; ; attempt++) {
    try {
      const response = await Network.fetchBytes(
        config.method ?? 'GET', config.url ?? input, config.headers ?? {}, config.data
      );
      if (response.status < 200 || response.status >= 300) throw Error('HTTP ' + response.status);
      let bytes = config.onResponse ? await config.onResponse(response.body) : response.body;
      if (config.modifyImage) bytes = await transformImage(config.modifyImage, bytes);
      return unwrapImageBuffer(bytes);
    } catch (error) {
      if (attempt || !allowRecovery || !config.onLoadFailed) throw error;
      config = lockRecovery
        ? await withImageHookLock(() => config.onLoadFailed())
        : await config.onLoadFailed();
      if (!config) throw error;
    }
  }
}
''';
