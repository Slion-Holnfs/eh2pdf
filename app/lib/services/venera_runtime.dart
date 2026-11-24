part of 'venera_library.dart';

class _Runtime {
  _Runtime(this.root, this.source, (String?, String?) settings)
    : host = _Host(_profile(root, source), _client(settings));
  final Directory root;
  final VeneraSource source;
  final _Host host;
  final vm = FlutterQjs(
    timeout: 5000,
    memoryLimit: 96 << 20,
    stackSize: 1 << 20,
  );

  Future<String> _script(String url, String version, {String? digest}) async {
    final file = _slot(root, 'scripts', jsonEncode([url, version]));
    if (file.existsSync()) {
      final bytes = file.readAsBytesSync();
      if (digest == null || sha256.convert(bytes).toString() == digest) {
        return utf8.decode(bytes);
      }
    }
    final bytes = await _fetch(host.http, _networkUri(url));
    if (digest != null && sha256.convert(bytes).toString() != digest) {
      throw const FormatException('图源 SDK 完整性验证失败');
    }
    final result = utf8.decode(bytes);
    _atomic(file, bytes);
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
    vm.evaluate('$_bridge\n;void 0;');
    vm.evaluate(
      '(() => {\n${scripts.last}\n;globalThis.__source = new $name();})(); void 0;',
      name: source.scriptUrl,
    );
    final key = vm.evaluate('__source.key');
    if (key != source.key) {
      throw FormatException('图源 key 与目录不一致 ($key / ${source.key})');
    }
    vm.evaluate('ComicSource.sources[__source.key]=__source; void 0;');
  }

  Future<dynamic> call(String op, List args) async {
    final json = await vm.evaluate(
      'runSource(${jsonEncode(op)},${jsonEncode(args)}).then(JSON.stringify)',
    );
    return json == null ? null : jsonDecode(json);
  }

  Future<List<String>> download(
    String id,
    String? chapter,
    Directory dir,
    void Function(int, int) progress,
  ) async {
    final urls = (await call('pages', [id, chapter]) as List).cast<String>();
    if (urls.isEmpty) throw StateError('图源返回空章节');
    dir.createSync(recursive: true);
    _atomic(File(p.join(dir.path, sourceCacheMarker)), [1]);
    Future<String> retrieve(int i) async {
      if (host.stopped) throw StateError('已取消');
      // Match the URL as well as the index in case the chapter changed after a pause.
      final prefix =
          '${(i + 1).toString().padLeft(6, '0')}-${_hash(urls[i]).substring(0, 16)}';
      final base = p.join(dir.path, prefix);
      final marker = File('$base.json');
      final ext = _read(marker);
      if (ext is String &&
          RegExp('^[a-z0-9]{1,5}\$').hasMatch(ext) &&
          File('$base.$ext').existsSync()) {
        return '$base.$ext';
      } else {
        final data = await vm.evaluate(
          'readPage(${jsonEncode([urls[i], id, chapter])})',
        );
        if (data is! Uint8List || !isImageMagic(data)) {
          throw FormatException('第 ${i + 1} 页未返回图片');
        }
        final extension = detectImageExt(data);
        final file = File('$base.$extension');
        _atomic(file, data);
        _write(marker, extension);
        return file.path;
      }
    }

    // Hooks may keep mutable chapter state or transform images in-place.
    // Plain image URLs can be fetched concurrently without reordering output.
    final parallel =
        vm.evaluate("typeof __source.comic.onImageLoad === 'function'") == true
        ? 1
        : 3;
    final files = <String>[];
    progress(0, urls.length);
    for (var start = 0; start < urls.length; start += parallel) {
      files.addAll(
        await Future.wait([
          for (var i = start; i < min(start + parallel, urls.length); i++)
            retrieve(i),
        ]),
      );
      progress(files.length, urls.length);
    }
    return files;
  }

  Future<void> close() async {
    await host.drain();
    vm.port.close();
    vm.close();
  }
}

const _bridge = r'''
const storedSetting = ComicSource.prototype.loadSetting;
ComicSource.prototype.loadSetting = function(key) {
  return storedSetting.call(this, key) ?? this.settings?.[key]?.default;
};
compute = async (script, ...args) => (0, eval)(script)(...args);

function entries(value) {
  return value instanceof Map ? [...value] : Object.entries(value ?? {});
}

function settingsFor(source) {
  const settings = {};
  for (const [key, field] of entries(source.settings)) {
    if (!['input', 'switch', 'select'].includes(field.type)) continue;
    settings[key] = {
      title: field.title || key,
      type: field.type,
      value: source.loadSetting(key),
      options: (field.options ?? []).map(option =>
        typeof option === 'object'
          ? {value: option.value, text: option.text ?? option.title ?? String(option.value)}
          : {value: option, text: String(option)}
      ),
    };
  }
  return settings;
}

async function searchBooks(search, query, page) {
  const options = (search?.optionList ?? []).map(field => {
    if (field.type === 'multi-select') return JSON.stringify(field.default ?? []);
    return field.default ?? String(field.options?.[0] ?? '').split('-')[0];
  });
  let result;
  if (search?.load) {
    result = await search.load(query, options, page);
  } else if (search?.loadNext) {
    const cursorKey = number => JSON.stringify([query, options, number]);
    const next = page === 1 ? null : sendMessage({method: 'cursor', key: cursorKey(page)});
    if (page > 1 && next == null) return [];
    result = await search.loadNext(query, options, next);
    sendMessage({method: 'cursor_save', key: cursorKey(page + 1), data: result?.next ?? null});
  } else {
    throw Error('此图源没有提供搜索接口');
  }
  return (result?.comics ?? []).map(book => [String(book.id), String(book.title ?? book.id)]);
}

async function bookDetails(comic, input) {
  let id = input;
  if (/^https?:\/\//i.test(input) && comic.link?.linkToId) id = await comic.link.linkToId(input);
  if (!id) throw Error('图源无法识别此链接');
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
  return [String(id), String(book.title ?? id), chapters];
}

async function runSource(operation, args) {
  const source = __source;
  const account = source.account;
  if (operation === 'fields') return account?.login ? ['账号','密码'] : (account?.loginWithCookies?.fields ?? []);
  if (operation === 'settings') return settingsFor(source);

  await source.init?.();
  switch (operation) {
    case 'login':
      if (account?.login) {
        await account.login(...args);
        source.saveData('account', args);
      } else if (account?.loginWithCookies?.validate) {
        if (!await account.loginWithCookies.validate(args)) throw Error('图源未接受登录信息');
      } else {
        throw Error('图源没有提供表单登录');
      }
      sendMessage({method:'signed_in'});
      return true;
    case 'search': return searchBooks(source.search, ...args);
    case 'details': return bookDetails(source.comic, args[0]);
    case 'pages': return (await source.comic.loadEp(...args)).images;
    default: throw Error('未知图源操作');
  }
}

async function transformImage(script, bytes) {
  const key = sendMessage({method: 'image_open', bytes});
  try {
    const transform = Function(script + ';return modifyImage;')();
    const image = await transform(new Image(key));
    return sendMessage({method: 'image_output', key: image.key});
  } finally {
    sendMessage({method: 'image_close'});
  }
}

async function readPage([input, comicId, chapterId]) {
  let config = await __source.comic.onImageLoad?.(input, comicId, chapterId) ?? {};
  for (let attempt = 0; ; attempt++) {
    try {
      const response = await Network.fetchBytes(
        config.method ?? 'GET', config.url ?? input, config.headers ?? {}, config.data
      );
      if (response.status < 200 || response.status >= 300) throw Error('HTTP ' + response.status);
      let bytes = config.onResponse ? await config.onResponse(response.body) : response.body;
      if (config.modifyImage) bytes = await transformImage(config.modifyImage, bytes);
      return ArrayBuffer.isView(bytes)
        ? bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength)
        : bytes;
    } catch (error) {
      if (attempt || !config.onLoadFailed) throw error;
      config = await config.onLoadFailed();
      if (!config) throw error;
    }
  }
}
''';
