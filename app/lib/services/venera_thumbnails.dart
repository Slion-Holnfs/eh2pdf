part of 'venera_library.dart';

final _thumbnailPool = Pool(3);
final _thumbnailCache = <(String, String, String), Uint8List>{};
int _thumbnailBytes = 0;

extension VeneraThumbnails on VeneraLibrary {
  String thumbnailSessionKey(VeneraSource source) =>
      _activeSession(_profileLocation(_dir, source)).path;

  Future<Uint8List> thumbnail(
    VeneraSource source,
    VeneraBook book,
    CancelToken cancel,
  ) => _thumbnailPool.withResource(() async {
    if (cancel.isCancelled) throw const DownloadInterrupt();
    final profile = _profile(_dir, source);
    final session = _activeSession(profile);
    final generation = _accountGeneration(_dir, source);
    void check() {
      if (cancel.isCancelled ||
          _activeSession(profile).path != session.path ||
          _accountGeneration(_dir, source) != generation) {
        throw const DownloadInterrupt();
      }
    }

    final url = book.cover!;
    final key = (session.path, source.version, url);
    final cached = _thumbnailCache.remove(key);
    if (cached != null) return _thumbnailCache[key] = cached;
    Uint8List bytes;
    if (book.thumbnailHook) {
      bytes = await _runSource(_dir.path, source, 'thumbnail', [
        url,
      ], cancel: cancel);
    } else {
      final net = _networkSettings(accountProxy(source), source);
      final http = _client(net);
      final host = _Host(
        session,
        profile,
        http,
        true,
        const {},
        check,
        proxy: net.proxy,
        directDns: net.directDns,
        ehViewerDirect: net.ehViewerDirect,
      );
      cancel.whenCancel.then((_) => host.stop());
      try {
        final result = await host.network({
          'http_method': 'GET',
          'url': url,
          'bytes': true,
        }, maxBytes: 8 << 20);
        if (result['status'] != 200) {
          throw HttpException('HTTP ${result['status']}');
        }
        bytes = result['body'] as Uint8List;
      } finally {
        host.stop();
      }
    }
    check();
    if (bytes.length > 8 << 20 || !isImageMagic(bytes)) {
      throw const FormatException('图源未返回有效的封面');
    }
    while (_thumbnailBytes + bytes.length > 12 << 20 &&
        _thumbnailCache.isNotEmpty) {
      _thumbnailBytes -= _thumbnailCache
          .remove(_thumbnailCache.keys.first)!
          .length;
    }
    _thumbnailBytes -= _thumbnailCache[key]?.length ?? 0;
    _thumbnailCache[key] = bytes;
    _thumbnailBytes += bytes.length;
    return bytes;
  });
}
