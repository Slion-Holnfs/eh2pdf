/// 桌面端「浏览器登录」:扫描本机已安装浏览器(Chrome/Chromium/Edge/Brave/
/// Vivaldi/Opera/Firefox)的 cookie 库,提取 e-hentai/exhentai 登录三要素。
///
/// 设计参考 JHenTai 的浏览器登录思路(登录后从浏览器取 Cookie);桌面端
/// 无统一 WebView,改为直接读取浏览器 cookie 存储:
///  - Firefox:cookies.sqlite 明文,直接读取;
///  - Chromium 系:sqlite 中 v10 加密值 → AES-128-CBC 解密
///    (Linux:keyring 口令或 "peanuts";Windows:DPAPI 解保护 Local State
///    中的密钥;新版 v20 应用绑定加密无法读取时跳过并提示)。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:ffi/ffi.dart' as ffi;
import 'package:path/path.dart' as p;
import 'package:pointycastle/export.dart' as pc;
import 'package:sqlite3/sqlite3.dart';
import 'package:win32/win32.dart';

/// 从某个浏览器 profile 提取到的 EH 登录 Cookie。
class BrowserCookieSource {
  const BrowserCookieSource({
    required this.browser,
    required this.profile,
    required this.site,
    required this.ipbMemberId,
    required this.ipbPassHash,
    this.igneous,
  });

  final String browser;
  final String profile;
  final EhSite site;
  final String ipbMemberId;
  final String ipbPassHash;
  final String? igneous;

  EhCookie get ehCookie => EhCookie(
    ipbMemberId: ipbMemberId,
    ipbPassHash: ipbPassHash,
    igneous: igneous,
  );

  String get display =>
      '$browser · $profile · ${site.host} · id:${ipbMemberId.substring(0, ipbMemberId.length.clamp(0, 2))}•••';
}

/// 扫描所有浏览器,返回去重后的登录 Cookie 来源列表。
///
/// 扫描主体在独立 isolate 中执行(sqlite/FFI/文件 IO 都是同步阻塞的,
/// 之前直接在 UI isolate 里跑会卡顿界面);临时目录设置为 0700,
/// 避免 Firefox 明文 cookie 库被系统其他用户读取。
Future<List<BrowserCookieSource>> scanBrowserCookies() =>
    Isolate.run(_scanBrowserCookiesSync);

/// 同步扫描主体(顶层函数,无捕获,可跨 isolate 发送)。
List<BrowserCookieSource> _scanBrowserCookiesSync() {
  final out = <BrowserCookieSource>[];
  final seen = <String>{};

  void add(BrowserCookieSource s) {
    final key = '${s.site.name}|${s.ipbMemberId}|${s.ipbPassHash}';
    if (seen.add(key)) out.add(s);
  }

  final isWin = Platform.isWindows;
  final isLinux = Platform.isLinux;
  if (!isWin && !isLinux) return out;

  final home =
      Platform.environment['HOME'] ??
      Platform.environment['USERPROFILE'] ??
      '.';
  final configRoot = isLinux
      ? p.join(home, '.config')
      : Platform.environment['LOCALAPPDATA'] ?? '.';
  final firefoxRoot = isLinux
      ? [p.join(home, '.mozilla', 'firefox')]
      : [
          p.join(
            Platform.environment['APPDATA'] ?? '.',
            'Mozilla',
            'Firefox',
            'Profiles',
          ),
        ];

  final chromiumSpecs = isLinux
      ? <(String, List<String>)>[
          ('Google Chrome', [p.join(configRoot, 'google-chrome')]),
          (
            'Chromium',
            [
              p.join(configRoot, 'chromium'),
              p.join(home, 'snap', 'chromium', 'common', 'chromium'),
            ],
          ),
          ('Microsoft Edge', [p.join(configRoot, 'microsoft-edge')]),
          ('Brave', [p.join(configRoot, 'BraveSoftware', 'Brave-Browser')]),
          ('Vivaldi', [p.join(configRoot, 'vivaldi')]),
          (
            'Opera',
            [p.join(configRoot, 'opera'), p.join(configRoot, 'opera-beta')],
          ),
        ]
      : <(String, List<String>)>[
          (
            'Google Chrome',
            [p.join(configRoot, 'Google', 'Chrome', 'User Data')],
          ),
          ('Chromium', [p.join(configRoot, 'Chromium', 'User Data')]),
          (
            'Microsoft Edge',
            [p.join(configRoot, 'Microsoft', 'Edge', 'User Data')],
          ),
          (
            'Brave',
            [p.join(configRoot, 'BraveSoftware', 'Brave-Browser', 'User Data')],
          ),
          ('Vivaldi', [p.join(configRoot, 'Vivaldi', 'User Data')]),
          ('Opera', [p.join(configRoot, 'Opera Software', 'Opera Stable')]),
        ];

  // ------------------------------------------------------------ Chromium 系
  for (final (browser, roots) in chromiumSpecs) {
    for (final root in roots) {
      final rootDir = Directory(root);
      if (!rootDir.existsSync()) continue;
      final keys = _chromiumKeys(root, isWin);
      final profiles = rootDir
          .listSync()
          .whereType<Directory>()
          .where(
            (d) =>
                p.basename(d.path) == 'Default' ||
                RegExp(r'^Profile \d+$').hasMatch(p.basename(d.path)),
          )
          .toList();
      if (profiles.isEmpty) continue;
      for (final profile in profiles) {
        for (final source in _readChromiumProfile(
          browser,
          p.basename(profile.path),
          profile.path,
          keys,
        )) {
          add(source);
        }
      }
    }
  }

  // ------------------------------------------------------------ Firefox
  for (final root in firefoxRoot) {
    if (!Directory(root).existsSync()) continue;
    for (final profile in _firefoxProfileDirs(root)) {
      for (final source in _readFirefoxProfile(
        'Firefox',
        p.basename(profile),
        profile,
      )) {
        add(source);
      }
    }
  }
  return out;
}

// ---------------------------------------------------------------- Chromium

/// 候选解密密钥:Linux 为 keyring 口令/"peanuts" 派生,Windows 为 DPAPI
/// 解保护后的 Local State 密钥。(在扫描 isolate 内同步执行)
List<Uint8List> _chromiumKeys(String root, bool isWin) {
  final keys = <Uint8List>[];
  if (isWin) {
    try {
      final state = File(p.join(root, 'Local State'));
      if (state.existsSync()) {
        final json =
            jsonDecode(state.readAsStringSync()) as Map<String, dynamic>;
        final b64 =
            ((json['os_crypt'] as Map?) ?? const {})['encrypted_key']
                as String?;
        if (b64 != null && b64.isNotEmpty) {
          final raw = base64Decode(b64);
          if (raw.length > 5 &&
              String.fromCharCodes(raw.sublist(0, 5)) == 'DPAPI') {
            final key = _dpapiUnprotect(raw.sublist(5));
            if (key != null) keys.add(key);
          }
        }
      }
    } catch (_) {}
  } else {
    // Linux:优先读 keyring(secret-tool),失败退回 Chrome 默认口令 "peanuts"
    final pass = _linuxKeyringPasswordSync();
    if (pass != null) keys.add(_deriveKey(pass));
    keys.add(_deriveKey('peanuts'));
  }
  return keys;
}

String? _linuxKeyringPasswordSync() {
  try {
    final r = Process.runSync('secret-tool', [
      'lookup',
      'application',
      'chrome',
    ], stdoutEncoding: utf8);
    final out = (r.stdout as String).trim();
    if (r.exitCode == 0 && out.isNotEmpty) return out;
  } catch (_) {}
  return null;
}

/// 安全临时目录:systemTemp 下 0700(浏览器 cookie 库含明文登录凭据,
/// 系统 /tmp 默认目录权限允许其他用户遍历,必须收紧)。
Directory _secureTempDir(String prefix) {
  final d = Directory.systemTemp.createTempSync(prefix);
  if (!Platform.isWindows) {
    try {
      Process.runSync('chmod', ['700', d.path]);
    } catch (_) {}
  }
  return d;
}

List<BrowserCookieSource> _readChromiumProfile(
  String browser,
  String profileName,
  String profileDir,
  List<Uint8List> keys,
) {
  final out = <BrowserCookieSource>[];
  try {
    final tmp = _secureTempDir('eh2pdf_cookies');
    try {
      // 新版 Chrome:<profile>/Network/Cookies;旧版:<profile>/Cookies
      final networkOk = _copySqliteSet(
        Directory(p.join(profileDir, 'Network')),
        'Cookies',
        tmp,
      );
      if (!networkOk) {
        _copySqliteSet(Directory(profileDir), 'Cookies', tmp);
      }
      final dbPath = p.join(tmp.path, 'Cookies');
      if (!File(dbPath).existsSync()) return out;
      final db = sqlite3.open(dbPath);
      try {
        final rows = db.select(
          'SELECT host_key, name, value, encrypted_value FROM cookies '
          'WHERE host_key LIKE ? OR host_key LIKE ?',
          ['%e-hentai.org', '%exhentai.org'],
        );
        String? memberId, passHash, igneous;
        for (final row in rows) {
          final name = row['name'] as String?;
          final host = row['host_key'] as String? ?? '';
          Uint8List? bytes;
          final v = row['value'];
          if (v is Uint8List && v.isNotEmpty) {
            bytes = v;
          } else if (v is String && v.isNotEmpty) {
            bytes = utf8.encode(v);
          } else {
            final ev = row['encrypted_value'];
            if (ev is Uint8List && ev.isNotEmpty) {
              bytes = decryptChromiumV10(ev, keys);
            }
          }
          if (bytes == null) continue;
          final text = _utf8Safe(bytes).trim();
          if (name == 'ipb_member_id') memberId ??= text;
          if (name == 'ipb_pass_hash') passHash ??= text;
          if (name == 'igneous' && host.contains('exhentai.org')) {
            igneous ??= text;
          }
        }
        if (_validId(memberId) && passHash != null && passHash.isNotEmpty) {
          out.add(
            BrowserCookieSource(
              browser: browser,
              profile: profileName,
              site: EhSite.ehentai,
              ipbMemberId: memberId!,
              ipbPassHash: passHash,
            ),
          );
          if (_validIgneous(igneous)) {
            out.add(
              BrowserCookieSource(
                browser: browser,
                profile: profileName,
                site: EhSite.exhentai,
                ipbMemberId: memberId,
                ipbPassHash: passHash,
                igneous: igneous,
              ),
            );
          }
        }
      } finally {
        db.dispose();
      }
    } finally {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    }
  } catch (_) {}
  return out;
}

/// 把 Cookies / -wal / -shm 三个文件拷到临时目录(避免浏览器写锁,并让
/// sqlite 可回放 WAL)。返回是否成功拷贝主库。
bool _copySqliteSet(Directory dir, String base, Directory tmp) {
  final main = File(p.join(dir.path, base));
  if (!main.existsSync()) return false;
  try {
    main.copySync(p.join(tmp.path, base));
    for (final suffix in ['-wal', '-shm']) {
      final f = File(p.join(dir.path, '$base$suffix'));
      if (f.existsSync()) f.copySync(p.join(tmp.path, '$base$suffix'));
    }
    return true;
  } catch (_) {
    return false;
  }
}

// ---------------------------------------------------------------- Firefox

List<String> _firefoxProfileDirs(String root) {
  final out = <String>[];
  final ini = File(p.join(root, 'profiles.ini'));
  if (ini.existsSync()) {
    try {
      String? current;
      final paths = <String>{};
      for (final line in ini.readAsLinesSync()) {
        final t = line.trim();
        if (t.startsWith('[') && t.endsWith(']')) {
          current = t.substring(1, t.length - 1);
        } else if (current != null &&
            current.startsWith('Profile') &&
            t.startsWith('Path=')) {
          paths.add(t.substring(5));
        }
      }
      for (final rel in paths) {
        final dir = Directory(p.join(root, rel));
        if (dir.existsSync()) out.add(dir.path);
      }
    } catch (_) {}
  }
  if (out.isEmpty) {
    try {
      out.addAll(
        Directory(root)
            .listSync()
            .whereType<Directory>()
            .where(
              (d) =>
                  p.basename(d.path).endsWith('.default') ||
                  p.basename(d.path).endsWith('.default-release'),
            )
            .map((d) => d.path),
      );
    } catch (_) {}
  }
  return out;
}

List<BrowserCookieSource> _readFirefoxProfile(
  String browser,
  String profileName,
  String profileDir,
) {
  final out = <BrowserCookieSource>[];
  try {
    final tmp = _secureTempDir('eh2pdf_cookies');
    try {
      if (!_copySqliteSet(Directory(profileDir), 'cookies.sqlite', tmp)) {
        return out;
      }
      final db = sqlite3.open(p.join(tmp.path, 'cookies.sqlite'));
      try {
        final rows = db.select(
          'SELECT host, name, value FROM moz_cookies '
          'WHERE host LIKE ? OR host LIKE ?',
          ['%e-hentai.org', '%exhentai.org'],
        );
        String? memberId, passHash, igneous;
        for (final row in rows) {
          final name = row['name'] as String?;
          final host = row['host'] as String? ?? '';
          final text = '${row['value'] ?? ''}'.trim();
          if (name == 'ipb_member_id') memberId ??= text;
          if (name == 'ipb_pass_hash') passHash ??= text;
          if (name == 'igneous' && host.contains('exhentai.org')) {
            igneous ??= text;
          }
        }
        if (_validId(memberId) && passHash != null && passHash.isNotEmpty) {
          out.add(
            BrowserCookieSource(
              browser: browser,
              profile: profileName,
              site: EhSite.ehentai,
              ipbMemberId: memberId!,
              ipbPassHash: passHash,
            ),
          );
          if (_validIgneous(igneous)) {
            out.add(
              BrowserCookieSource(
                browser: browser,
                profile: profileName,
                site: EhSite.exhentai,
                ipbMemberId: memberId,
                ipbPassHash: passHash,
                igneous: igneous,
              ),
            );
          }
        }
      } finally {
        db.dispose();
      }
    } finally {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    }
  } catch (_) {}
  return out;
}

// ---------------------------------------------------------------- 加解密

Uint8List _deriveKey(String password) {
  final derivator = pc.PBKDF2KeyDerivator(pc.HMac(pc.SHA1Digest(), 64))
    ..init(pc.Pbkdf2Parameters(utf8.encode('saltysalt'), 1, 16));
  return derivator.process(utf8.encode(password));
}

/// 解密 Chromium v10 加密值(v10 | iv16 | AES-128-CBC ciphertext,PKCS7)。
/// v11/v20(应用绑定加密)无法解密,返回 null。公开以便单元测试。
Uint8List? decryptChromiumV10(Uint8List blob, List<Uint8List> keys) {
  if (blob.length < 3 + 16 + 16) return null;
  final prefix = String.fromCharCodes(blob.sublist(0, 3));
  if (prefix != 'v10') return null;
  final iv = blob.sublist(3, 19);
  final ct = blob.sublist(19);
  if (ct.isEmpty || ct.length % 16 != 0) return null;
  for (final key in keys) {
    try {
      final cipher = pc.CBCBlockCipher(pc.AESEngine())
        ..init(
          false,
          pc.ParametersWithIV<pc.KeyParameter>(pc.KeyParameter(key), iv),
        );
      // pointycastle 4.x:process 仅处理单块,多块需逐块 processBlock
      final padded = Uint8List(ct.length);
      for (var off = 0; off < ct.length; off += 16) {
        cipher.processBlock(ct, off, padded, off);
      }
      if (padded.isEmpty) continue;
      // 手动 PKCS7 去填充(密文必为 16 字节倍数,Chrome 侧已填充)
      final padLen = padded.last;
      if (padLen < 1 || padLen > 16 || padLen > padded.length) continue;
      var valid = true;
      for (var i = padded.length - padLen; i < padded.length; i++) {
        if (padded[i] != padLen) {
          valid = false;
          break;
        }
      }
      if (!valid) continue;
      return Uint8List.sublistView(padded, 0, padded.length - padLen);
    } catch (_) {}
  }
  return null;
}

/// Windows:DPAPI 解保护(Local State 里的加密密钥)。仅 Windows 调用。
Uint8List? _dpapiUnprotect(Uint8List data) {
  try {
    final dataIn = ffi.calloc.allocate<CRYPT_INTEGER_BLOB>(
      sizeOf<CRYPT_INTEGER_BLOB>(),
    );
    final dataOut = ffi.calloc.allocate<CRYPT_INTEGER_BLOB>(
      sizeOf<CRYPT_INTEGER_BLOB>(),
    );
    final blob = ffi.calloc.allocate<Uint8>(data.length);
    try {
      blob.asTypedList(data.length).setAll(0, data);
      dataIn.ref.cbData = data.length;
      dataIn.ref.pbData = blob;
      final result = CryptUnprotectData(
        dataIn,
        nullptr,
        nullptr,
        nullptr,
        0,
        dataOut,
      );
      if (!result.value || dataOut.ref.pbData == nullptr) return null;
      final bytes = dataOut.ref.pbData.asTypedList(dataOut.ref.cbData);
      return Uint8List.fromList(bytes);
    } finally {
      if (dataOut.ref.pbData != nullptr) {
        LocalFree(HLOCAL(dataOut.ref.pbData));
      }
      ffi.calloc.free(dataIn);
      ffi.calloc.free(dataOut);
      ffi.calloc.free(blob);
    }
  } catch (_) {
    return null;
  }
}

// ---------------------------------------------------------------- 工具

bool _validId(String? s) =>
    s != null && s.isNotEmpty && s != '0' && RegExp(r'^\d+$').hasMatch(s);

bool _validIgneous(String? s) =>
    s != null &&
    s.isNotEmpty &&
    !const {'null', 'mystery', 'deleted'}.contains(s);

String _utf8Safe(Uint8List bytes) {
  try {
    return utf8.decode(bytes);
  } catch (_) {
    return latin1.decode(bytes);
  }
}
