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
    final aliases = url == _sdkUrl
        ? [_sdkRaw, _sdkUrl]
        : veneraStorageAliases(url);
    final slots = aliases.map(
      (alias) => _slot(root, 'scripts', jsonEncode([alias, version])),
    );
    final file = slots.where((f) => f.existsSync()).firstOrNull ?? slots.first;
    if (file.existsSync()) {
      final bytes = utf8.encode(
        CredentialVault.readText(file, _fileLabel(file)),
      );
      if (digest == null || sha256.convert(bytes).toString() == digest) {
        return utf8.decode(bytes);
      }
    }
    final bytes = await host.fetchScript(_networkUri(veneraFetchUrl(url)));
    if (digest != null && sha256.convert(bytes).toString() != digest) {
      throw const FormatException('图源 SDK 完整性验证失败');
    }
    final result = utf8.decode(bytes);
    CredentialVault.atomicText(
      file,
      CredentialVault.encrypt(result, _fileLabel(file)),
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
      'const officialGallery = ${source.isEhGallery}, officialPicacg = ${source.isOfficialPicacg}, '
      'publicFavoriteFolders = ${source.hasPublicFavoriteFolders}, officialHappy = ${source._official('happy')};\n$_bridge\n;void 0;',
    );
    vm.evaluate(
      '(() => {\n${scripts.last}\n;globalThis.__source = new $name();})(); void 0;',
      name: source.scriptUrl,
    );
    final key = vm.evaluate('__source.key');
    if (key != source.key) {
      throw FormatException('图源 key 与目录不一致 ($key / ${source.key})');
    }
    vm.evaluate(
      'ComicSource.sources[__source.key]=__source; if (officialGallery) installGalleryFallback(__source); void 0;',
    );
    if (source.isOfficialWnacg) {
      vm.evaluate('installWnacgBrowser(__source); void 0;');
    }
    if (source._official('hitomi')) {
      vm.evaluate('prepareHitomiChapter(__source); void 0;');
    }
    if (source._official('jm')) {
      vm.evaluate(_jmCheckInBridge, name: 'eh2pdf/jm-checkin.js');
      vm.evaluate(
        'preserveListCounts(__source,"total_photos"); preserveJmCounts(__source); void 0;',
      );
    } else if (source._official('hcomic')) {
      vm.evaluate(
        'preserveListCounts(__source,"num_pages"); preserveHcomicCounts(__source); void 0;',
      );
    }
    final daily = source._official('jm')
        ? 'dailyCheckIn'
        : source._official('zaimanhua')
        ? 'signTask'
        : source.isEhGallery
        ? 'checkEHEvent'
        : null;
    if (daily != null) {
      _hasDailyWork =
          vm.evaluate(
            'installDailyTask(__source, ${jsonEncode(daily)}, ${jsonEncode(host.operation)})',
          ) ==
          true;
    }
    if (source.isOfficialWnacg || source._official('jm')) {
      vm.evaluate(
        'restoreMirrorSettings(__source, ${source.isOfficialWnacg}, '
        '${jsonEncode(host.launchId)}); void 0;',
      );
    }
    final catalog = Uri.parse(defaultVeneraIndex);
    final scriptUrl = veneraFetchUrl(source.scriptUrl);
    if (source.key == 'nhentai' &&
        scriptUrl == catalog.resolve('nhentai.js').toString()) {
      vm.evaluate('preserveNhTitles(__source); void 0;');
    } else if (source.key == 'manga_dex' &&
        scriptUrl == catalog.resolve('manga_dex.js').toString()) {
      vm.evaluate('preserveMangaDexNames(__source); void 0;');
    }
  }

  Future<dynamic> call(String op, List args) async {
    final json = await vm.evaluate(
      'runSource(${jsonEncode(op)},${jsonEncode(args)}).then(JSON.stringify)',
    );
    if (host.folderReadFailure case final failure?) throw failure;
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
      late String extension;
      try {
        extension = await readImage(url, number, base);
      } on FileSystemException {
        rethrow;
      } catch (_) {
        final alternate = host.pageAlternates[url];
        if (alternate == null) rethrow;
        host.checkSession();
        extension = await readImage(alternate, number, base);
      }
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

  Future<void> close() async {
    await host.drain();
    vm.port.close();
    vm.close();
  }
}

const _bridge = r'''
const sdkFetchBytes = Network.fetchBytes, sdkSendMessage = globalThis.sendMessage;
let wnacgBrowser = false;

// Prime keeps one instance alive. Here search, details and download may each
// run in their own isolate, even concurrently for the same signed-in account.
let dailyWork;
let prepareMirrorSettings;
function installDailyTask(source, name, operation) {
  const original = source[name];
  if (typeof original !== 'function') return false;
  const setting = {dailyCheckIn:'dailyCheckInTask', signTask:'signTask', checkEHEvent:'ehevent'}[name];
  const automatic = ['search','favorites','favoriteFolders','details','pages','download','pageCount','archives','archiveUrl'].includes(operation);
  if (name === 'signTask') {
    // This source records the date on HTTP 200 before checking its business
    // result. Reject that one response before it can suppress a later retry.
    const post = Network.post;
    Network.post = async function(url, ...args) {
      const response = await post.call(this, url, ...args);
      if (url === 'https://i.zaimanhua.com/lpi/v1/task/sign_in' &&
          (response.status !== 200 || ![0,'0'].includes(JSON.parse(response.body).errno))) {
        throw Error('签到未获图源确认');
      }
      return response;
    };
  } else if (name === 'checkEHEvent') {
    // A challenge can be returned as HTTP 200. Only a news/event document
    // may advance the source's UTC day stamp.
    const get = Network.get;
    Network.get = async function(url,...args) {
      const response = await get.call(this,url,...args);
      if (url === 'https://e-hentai.org/news.php') {
        if (response.status !== 200) throw Error('黎明事件请求失败');
        const doc = new HtmlDocument(response.body);
        try {
          if (!doc.querySelector('#newsouter, #eventpane')) throw Error('站点未返回新闻页');
        } finally { doc.dispose(); }
      }
      return response;
    };
  }
  let attempted = false;
  let messages;
  const showMessage = UI.showMessage;
  UI.showMessage = message => {
    if (messages) messages.push(settingText(source,message));
    else showMessage(message);
  };
  source[name] = function(...args) {
    const manual = name === 'dailyCheckIn' && args[0] !== true && operation === 'settingAction';
    if (!manual && (!automatic || !this.isLogged || !this.loadSetting(setting))) return;
    if (attempted || !sdkSendMessage({method:'claim_daily'})) {
      if (manual) throw Error('此账号的签到正在进行中');
      return;
    }
    attempted = true;
    if (!manual) messages = [];
    const work = Promise.resolve().then(() => original.apply(this,args));
    dailyWork = work.then(() => {
      for (const message of messages ?? []) sdkSendMessage({method:'daily_notice',message});
    }, () => {
      if (!manual) sdkSendMessage({method:'daily_failure'});
    }).finally(() => { messages = null; sdkSendMessage({method:'daily_finished'}); });
    return manual ? work : dailyWork;
  };
  return true;
}

function restoreMirrorSettings(source, wnacg, launch) {
  const update = wnacg ? 'overwriteDomains' : 'overwriteApiDomains';
  const refresh = wnacg ? 'refreshDomains' : 'refreshApiDomains';
  if (typeof source[update] !== 'function' || typeof source[refresh] !== 'function') return;
  const originalUpdate = source[update].bind(source), originalRefresh = source[refresh].bind(source);
  if (!wnacg) {
    // JM's logout passes mirror hostnames to the SDK's URL-based cookie API.
    const clear = Network.deleteCookies.bind(Network);
    Network.deleteCookies = url => clear(/^[a-z0-9.-]+$/i.test(url) ? 'https://'+url+'/' : url);
  }
  const key = '_eh2pdf_mirrors_v1';
  const saved = source.loadData(key);
  const domains = saved?.domains ?? source.constructor.fallbackServers;
  if (Array.isArray(domains) && domains.length) originalUpdate(domains);
  source[update] = function(domains) {
    originalUpdate(domains);
    if (domains?.length) this.saveData(key,{domains,launch});
  };
  source[refresh] = function(manual) {
    if (!manual && this.loadData(key)?.launch === launch) return;
    return originalRefresh(manual);
  };
  prepareMirrorSettings = async () => {
    if (wnacg && !saved?.domains?.length && source.loadSetting('refreshDomainsOnStart')) {
      await source[refresh](false);
    }
  };
  if (!wnacg && typeof source.refreshImgUrl === 'function' && typeof source.overwriteImgUrl === 'function') {
    const stream = source.loadSetting('imageStream');
    const imageKey = '_eh2pdf_jm_image_' + stream;
    const image = source.loadData(imageKey);
    const apply = source.overwriteImgUrl.bind(source), fetch = source.refreshImgUrl.bind(source);
    if (image?.url) apply(image.url);
    source.overwriteImgUrl = url => { apply(url); if (url) source.saveData(imageKey,{url,launch}); };
    let pending;
    source.refreshImgUrl = manual => {
      if (!manual && image?.launch === launch) return;
      pending = Promise.resolve(fetch(manual));
      pending.catch(() => {}); // init() below owns the source's detached promise.
      return pending;
    };
    const init = source.init?.bind(source);
    source.init = async () => {
      await init?.();
      // The source has a fallback CDN. A failed discovery must not prevent a
      // search or download from using a cached (or built-in) endpoint.
      if (pending) await pending.catch(() => {});
    };
  }
}

// Older official scripts POST two fields and cannot present the site's captcha.
function installWnacgBrowser(source) {
  const account = source.account;
  if (!account || typeof account.loginWithWebview?.checkStatus === 'function') return;
  const base = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(source), 'baseUrl')?.get;
  if (!base) return;
  const configuredUrl = () => base.call(source).trim().replace(/\/+$/, '');
  const apex = /^https:\/\/wnacg\.com(?::443)?$/i;
  const loginOrigin = () => configuredUrl().replace(apex, 'https://www.wnacg.com');
  Object.defineProperty(source, 'baseUrl', {get() {
    const configured = configuredUrl();
    // A host-only www cookie belongs on www. Keep older form sessions on their original host.
    return apex.test(configured) && this.loadData('_browserOrigin') === 'https://www.wnacg.com'
      ? 'https://www.wnacg.com' : configured;
  }});
  delete account.login;
  wnacgBrowser = true;
  account.loginWithWebview = {
    get url() { return loginOrigin() + '/users-login.html'; },
    checkStatus: (_url, _title, page) => sdkSendMessage({
      method:'wnacg_session', url:loginOrigin(), page:page ?? null
    }),
    onLoginSuccess: () => source.saveData('_browserOrigin', loginOrigin()),
  };
}
// Hitomi's page manifest lives on the source instance populated by loadInfo.
// The download worker has a fresh instance even after the UI opened details.
function prepareHitomiChapter(source) {
  const comic = source.comic;
  if (!('galleryCache' in source) || !comic?.loadInfo || !comic.loadEp) return;
  const loadEp = comic.loadEp.bind(comic);
  comic.loadEp = async (id, chapter) => {
    const cache = source.galleryCache;
    if (String(cache?.gid) !== String(id) || !Array.isArray(cache?.files)) {
      await comic.loadInfo(id);
    }
    return loadEp(id, chapter);
  };
}
const storedSetting = ComicSource.prototype.loadSetting;
ComicSource.prototype.loadSetting = function(key) {
  // Some catalogs replace a setting definition with the value published by
  // their API during init. An explicit account setting still takes priority.
  const field = this.settings?.[key];
  const fallback = field != null && typeof field === 'object' ? field.default : field;
  const value = storedSetting.call(this, key) ?? fallback;
  if (officialPicacg && key === 'base_url' && typeof value === 'string') {
    return (value.trim() || String(fallback ?? '')).replace(/\/+$/, '');
  }
  return value;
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
function preserveBookFields(ctor) {
  return new Proxy(ctor, {construct(target, args, newTarget) {
    const book = Reflect.construct(target, args, newTarget);
    const extra = args[0];
    for (const key of ['authors','author','artists','artist','uploader','rating','tagStyles','tagNames',
                       'titles','altTitles',...titleFields,...countFields]) {
      if (book[key] == null && extra?.[key] != null) book[key] = extra[key];
    }
    return book;
  }});
}
Comic = preserveBookFields(Comic);
ComicDetails = preserveBookFields(ComicDetails);

function preserveListCounts(source, field) {
  if (typeof source.parseComic !== 'function') return;
  const parse = source.parseComic.bind(source);
  source.parseComic = row => {
    const book = parse(row), count = positiveCount(row?.[field]);
    if (book && count != null) book.pageCount = count;
    return book;
  };
}

// JM's decrypted album response contains the total for all chapters. Its
// ComicDetails constructor keeps the series but discards that total.
function preserveJmCounts(source) {
  const comic = source.comic;
  if (typeof source.get !== 'function' || typeof comic?.loadInfo !== 'function') return;
  const counts = new Map(), get = source.get.bind(source), load = comic.loadInfo.bind(comic);
  source.get = async (url, ...args) => {
    const body = await get(url, ...args);
    const album = /\/album\?id=(\d+)(?:&|$)/.exec(url);
    if (!album || typeof body !== 'string') return body;
    const data = JSON.parse(body);
    if (!data || typeof data !== 'object') return body;
    const count = positiveCount(data.total_photos);
    if (count != null) counts.set(album[1], count);
    // Recommendations are optional and some versions of the catalog map
    // them unconditionally, before returning the otherwise valid album.
    if (data.related_list == null && typeof data.name === 'string') {
      data.related_list = [];
      return JSON.stringify(data);
    }
    return body;
  };
  comic.loadInfo = async id => {
    const book = await load(id);
    const count = counts.get(String(id).replace(/^jm/i,''));
    if (book && count != null) book.pageCount = count;
    return book;
  };
}

// HComic includes num_pages in the same detail document used to build its chapter ID.
function preserveHcomicCounts(source) {
  if (typeof source.extractData !== 'function' || typeof source.comic?.loadInfo !== 'function') return;
  const extract = source.extractData.bind(source), load = source.comic.loadInfo.bind(source.comic);
  const counts = new Map();
  source.extractData = (...args) => {
    const data = extract(...args), row = data?.comic, count = positiveCount(row?.num_pages);
    if (row?.id != null && count != null) counts.set(String(row.id),count);
    return data;
  };
  source.comic.loadInfo = async id => {
    const book = await load(id), count = counts.get(String(id).split('|')[0]);
    if (book && count != null) book.pageCount = count;
    return book;
  };
}

class GalleryAccessError extends Error {}

function installGalleryFallback(source) {
  // The encounter is carried with this gallery's details. Background metadata
  // refreshes must never present a dialog or launch a link.
  const showDialog = UI.showDialog;
  UI.showDialog = (title,...rest) => {
    if (title !== 'HentaiVerse') return showDialog(title,...rest);
  };
  // The catalog's empty-page handler deletes EX cookies and copies EH's jar
  // over them. Login and the HTTP handoff already establish the profile's
  // session. A failed list request must not discard its site-issued igneous.
  if (typeof source.onLoadFailed === 'function') {
    source.onLoadFailed = async () => {
      throw new GalleryAccessError('请检查当前账号和画廊访问权限');
    };
  }
  const comic = source.comic;
  if (typeof comic?.loadInfo !== 'function') return;
  const load = comic.loadInfo.bind(comic);
  comic.loadInfo = async id => {
    try { return await load(id); }
    catch (error) {
      if (!(error instanceof TypeError)) throw error;
      const page = sdkSendMessage({method:'gallery_detail', id});
      if (!page?.title) throw Error('站点未返回可读取的画廊详情，请检查当前账号和画廊访问权限');
      return {...page, stars:page.rating};
    }
  };
}

// This catalog adapter chooses the English field before constructing Comic.
// Keep the Japanese field from the very same response, without a second fetch.
function preserveNhTitles(source) {
  if (typeof source.parseComicFromApi === 'function') {
    const parse = source.parseComicFromApi.bind(source);
    source.parseComicFromApi = item => {
      const book = parse(item);
      if (book && item?.japanese_title) book.japaneseTitle = item.japanese_title;
      return book;
    };
  }
  if (typeof source.sendAuthRequest !== 'function' || typeof source.comic?.loadInfo !== 'function') return;
  const request = source.sendAuthRequest.bind(source);
  const titles = new Map();
  source.sendAuthRequest = async (...args) => {
    const response = await request(...args);
    const id = /\/galleries\/(\d+)(?:\?|$)/.exec(String(args[1]))?.[1];
    if (args[0] === 'GET' && id && response?.status === 200) {
      try {
        const data = JSON.parse(response.body);
        const japanese = data.title?.japanese ?? data.japanese_title;
        if (typeof japanese === 'string' && japanese.trim()) titles.set(id, japanese);
      } catch (_) { /* Keep the source's own error handling. */ }
    }
    return response;
  };
  const load = source.comic.loadInfo.bind(source.comic);
  source.comic.loadInfo = async id => {
    const book = await load(id);
    const key = String(typeof source.normalizeComicId === 'function' ? source.normalizeComicId(id) : id);
    if (book && titles.has(key)) book.japaneseTitle = titles.get(key);
    return book;
  };
}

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
// MangaDex's detail constructor drops localized fields from its parsed list item.
// The same manga response also contains the localized names of its tags.
function preserveMangaDexNames(source) {
  const api = source.api, comic = source.comic;
  if (typeof api?.parseComic !== 'function' || typeof comic?.loadInfo !== 'function') return;
  const known = new Map(), parse = api.parseComic.bind(api), load = comic.loadInfo.bind(comic);
  api.parseComic = data => {
    const book = parse(data);
    if (!book || !data?.attributes) return book;
    const attr = data.attributes;
    const japanese = localizedTitle(attr.title,japaneseLocales) || localizedTitle(attr.altTitles,japaneseLocales);
    const names = {};
    for (const tag of attr.tags ?? []) {
      const labels = tag?.attributes?.name;
      const chinese = localizedTitle(labels,chineseLocales);
      if (labels?.en && chinese) names[labels.en] = chinese;
    }
    if (japanese) book.japaneseTitle = japanese;
    book.tagNames = {...book.tagNames,...names};
    known.set(String(book.id),{japaneseTitle:japanese,tagNames:names});
    return book;
  };
  comic.loadInfo = async id => {
    const book = await load(id), extra = known.get(String(id));
    if (book && extra) {
      if (extra.japaneseTitle) book.japaneseTitle = extra.japaneseTitle;
      book.tagNames = {...extra.tagNames,...book.tagNames};
    }
    return book;
  };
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
  // The official EH detail script defaults maxPage to 1 if its Length cell is missing.
  const counts = [page.pageCount,...countFields.map(k=>book[k])];
  if (!(detail && officialGallery)) counts.push(book.maxPage);
  return {
    japaneseTitle:clean(page.japaneseTitle)||japanese||
      (detail && officialGallery ? clean(book.subtitle)||clean(book.subTitle) : '')||null,
    pageCount:counts.map(positiveCount).find(v=>v!=null) ?? labeledPageCount(book),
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
  if (officialHappy && settings.originalImage?.type === 'switch') {
    return {key:'originalImage',...settings.originalImage,options:[{value:false,text:'网页画质'},{value:true,text:'原图画质'}]};
  }
  return null;
}

function sourceSettings(settings, quality = qualityField(settings)) {
  if (quality) delete settings[quality.key];
  // This application has no comment reader. Keep the saved source value for
  // script compatibility without presenting a control that cannot affect a task.
  if (officialHappy) delete settings.commentOrder;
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
  const web = wnacgBrowser || (!!account?.loginWithWebview?.url && typeof account.loginWithWebview.checkStatus === 'function');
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
    publicFavoriteFolders: publicFavoriteFolders && !!f?.loadFolders,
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
  if (!publicFavoriteFolders && s.account && !s.isLogged) throw Error('请先登录当前图源的账号');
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
      page = {pageCount:doc?.maxPage};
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
    if (officialGallery && !accountOnly && error instanceof GalleryAccessError &&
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
  const wnLogin = wnacgBrowser && ['webUrl','webFields','browserLogin','webLogin','probeAccount'].includes(operation);
  if (wnLogin && Number(source.loadSetting('domainSelection') ?? 0) !== 0) await source.init?.();
  if (operation === 'webUrl') return web?.url;
  if (operation === 'webFields') return {
    url:web?.url, fields:wnacgBrowser ? ['Cookie'] : (account?.loginWithCookies?.validate ? account.loginWithCookies.fields : null),
  };
  if (operation === 'settings') return settingsFor(source);
  if (operation === 'sourceSettings') {
    await prepareMirrorSettings?.();
    return sourceSettings(settingsFor(source));
  }
  if (operation === 'settingAction') {
    // JM/WNACG mirror actions use their restored routes and ask before applying.
    // Running their startup refresh here would bypass that confirmation.
    if (!prepareMirrorSettings) await source.init?.();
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
      if (wnacgBrowser) {
        if (!source.isLogged) return 'signedOut';
        try {
          return await sdkSendMessage({method:'wnacg_session',url:source.baseUrl}) ? 'available' : 'signedOut';
        } catch (_) { return 'inconclusive'; }
      }
      return probeSource(source,true);
    case 'login':
      if (account?.login) {
        if (officialPicacg && args.length === 2) args[0] = args[0].trim();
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
      const signedIn = wnacgBrowser
        ? await web.checkStatus(page.url, page.title, page)
        : await web.checkStatus(page.url, page.title);
      if (!signedIn) return false;
      await web.onLoginSuccess?.();
      if (source.loadData('account') == null) source.saveData('account', 'ok');
      sendMessage({method:'signed_in'});
      return true;
    }
    case 'webLogin': {
      if (wnacgBrowser) {
        if (!await sdkSendMessage({method:'wnacg_session',url:web.url,expectedOrigin:args[1] ?? null,cookie:args[0].Cookie}))
          throw Error('站点未确认登录状态');
        await web.onLoginSuccess();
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
    if (canStreamImageConfig(config)) {
      const plan = {
        stream: true,
        url: String(config.url ?? input),
        headers: config.headers ?? {},
      };
      if (typeof config.onLoadFailed === 'function') {
        const token = nextRecoveryToken++;
        pendingRecoveries.set(token, config.onLoadFailed);
        plan.recoveryToken = token;
      }
      unlock();
      return JSON.stringify(plan);
    }
    const method = (config.method ?? 'GET').toUpperCase();
    const independent = comic.parallelImageDownloads === true || (
      !config.onResponse && method === 'GET'
    );
    if (independent && Network.fetchBytes === sdkFetchBytes &&
        globalThis.sendMessage === sdkSendMessage) {
      unlock();
    }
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

  // A hook's response callback may update shared state for the next page.
  // Plain SDK GETs (even with onLoadFailed) can overlap once configs are prepared.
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
    const independent = comic.parallelImageDownloads === true || (
      !config.onResponse &&
      (config.method ?? 'GET').toUpperCase() === 'GET'
    );
    if (independent && Network.fetchBytes === sdkFetchBytes &&
        globalThis.sendMessage === sdkSendMessage) unlock();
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
