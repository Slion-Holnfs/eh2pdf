/// 图廊缓存清单:按页记录文件 SHA-1 与 f_shash,支持哈希校验与增量复用。
///
/// 作用等价于 JHenTai 的"图片哈希服务端校验 + 旧画廊迁移"特性,但完全本地:
/// EH 图片服务本身是 SHA-1 内容寻址(/r/<sha1> 与 hath.network 路径内嵌),
/// 无需依赖 JHenTai 私有 HMAC 服务器。
library;

import '../storage/credential_vault.dart';
import 'dart:io';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// 字节的 SHA-1(16 进制小写)。
String sha1Hex(List<int> bytes) => sha1.convert(bytes).toString();

/// 单页条目。
class ManifestPage {
  const ManifestPage(
      {required this.page,
      required this.sha1,
      this.file,
      this.fshash,
      this.size,
      this.requestedSize,
      this.url});

  final int page;

  /// 下载文件的 SHA-1(字节级完整性依据)。
  final String sha1;

  /// 缓存文件名(相对清单目录)。
  final String? file;

  /// 站点 f_shash(内容身份令牌,供漂移检测)。
  final String? fshash;

  /// 实际下载尺寸(resample=重采样 1280x,original=原图)。
  final String? size;

  /// 用户请求的尺寸。原图因配额回退重采样时，此字段仍为 original，
  /// [size] 则为 resample，既能准确审计，也允许本次回退结果断点复用。
  final String? requestedSize;

  /// 生成该条目的图页 URL。URL 变化时即使页码相同也不能复用旧文件。
  final String? url;

  Map<String, Object?> toJson() => {
        'page': page,
        'sha1': sha1,
        'file': file,
        'fshash': fshash,
        'size': size,
        'requested_size': requestedSize,
        'url': url,
      };

  factory ManifestPage.fromJson(Map<String, dynamic> j) => ManifestPage(
        page: (j['page'] as num).toInt(),
        sha1: j['sha1'] as String,
        file: switch (j['file']) {
          final String name
              when name.isNotEmpty &&
                  !name.contains('/') &&
                  !name.contains(r'\') &&
                  name != '.' &&
                  name != '..' &&
                  !name.contains(':') =>
            name,
          _ => null,
        },
        fshash: j['fshash'] as String?,
        size: j['size'] as String?,
        requestedSize: j['requested_size'] as String?,
        url: j['url'] as String?,
      );
}

/// {gid}/manifest.json 的读写。
class GalleryManifest {
  GalleryManifest(
      {required this.gid, required this.token, Map<int, ManifestPage>? pages})
      : pages = pages ?? {};

  final int gid;
  final String token;
  final Map<int, ManifestPage> pages;

  static String pathFor(String cacheRoot, int gid) =>
      p.join(cacheRoot, '$gid', 'manifest.json');

  static GalleryManifest load(String cacheRoot, int gid, {String? token}) {
    final f = File(pathFor(cacheRoot, gid));
    if (!f.existsSync()) return GalleryManifest(gid: gid, token: token ?? '');
    try {
      final j = CredentialVault.readJson(f, 'gallery-manifest/$gid')
          as Map<String, dynamic>;
      final storedToken = j['token'] as String? ?? '';
      if (token != null && storedToken != token) {
        // 同一 gid 的 token 变化表示画廊内容已漂移；旧页不能静默复用。
        return GalleryManifest(gid: gid, token: token);
      }
      return GalleryManifest(
        gid: gid,
        token: storedToken.isEmpty ? token ?? '' : storedToken,
        pages: {
          for (final e in (j['pages'] as List? ?? const []))
            if (e is Map)
              (e['page'] as num).toInt():
                  ManifestPage.fromJson(e.cast<String, dynamic>()),
        },
      );
    } on VaultException {
      rethrow;
    } catch (_) {
      return GalleryManifest(gid: gid, token: token ?? '');
    }
  }

  static int _tmpSeq = 0;

  void save(String cacheRoot) {
    try {
      final f = File(pathFor(cacheRoot, gid));
      f.parent.createSync(recursive: true);
      // 唯一临时名 + rename:崩溃残留不会覆盖未来新清单,rename 保证原子
      final tmp = File(
          '${f.path}.tmp.${DateTime.now().microsecondsSinceEpoch}_${_tmpSeq++}');
      tmp.writeAsStringSync(CredentialVault.encrypt(
          jsonEncode({
            'gid': gid,
            'token': token,
            'pages': [for (final e in pages.values) e.toJson()],
          }),
          'gallery-manifest/$gid'));
      tmp.renameSync(f.path);
    } catch (_) {
      // 清单写入失败不致命(仅失去增量复用)
    }
  }
}

final _cacheFileName = RegExp(
  r'^(?:\d{3,}\.(?:jpe?g|png|webp|gif|avif|bmp|tiff?|part)|manifest\.json(?:\.tmp\.\d+(?:_\d+)?)?|'
  r'\.(?:aah(?:\.res)?(?:-[\w-]+)?|official-(?:org|res))\.(?:json|part(?:\.segment\.\d+|\.segments\.json)?))$',
  caseSensitive: false,
);

/// 清理本应用生成的页文件、清单与归档分片。自定义目录可能同时存放成品、
/// 用户文件或符号链接，不递归删除。返回释放的字节数，未匹配时返回 null。
Future<int?> clearGalleryCache(Directory directory) async {
  if (!RegExp(r'^\d+$').hasMatch(p.basename(directory.path)) ||
      await FileSystemEntity.type(directory.path, followLinks: false) !=
          FileSystemEntityType.directory) {
    return null;
  }
  int? bytes;
  await for (final entry in directory.list(followLinks: false)) {
    if (entry is! File || !_cacheFileName.hasMatch(p.basename(entry.path)))
      continue;
    final length = await entry.length();
    await entry.delete();
    bytes = (bytes ?? 0) + length;
  }
  if (bytes != null && await directory.list(followLinks: false).isEmpty) {
    // 非递归删除，即便检查后有新文件写入也会保留。
    await directory.delete();
  }
  return bytes;
}
