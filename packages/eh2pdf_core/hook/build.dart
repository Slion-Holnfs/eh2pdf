import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
// Reuse the checksums, extraction and locking of the same TLS SDK as ECH.
// ignore: implementation_imports
import 'package:ech_http/src/build_support/prebuilt.dart';
import 'package:hooks/hooks.dart';
import 'package:path/path.dart' as p;

import 'native_engines.dart';

const _libaomUrl =
    'https://storage.googleapis.com/aom-releases/libaom-3.15.3.tar.gz';
const _libaomSha256 =
    '12c01dc731ed7b5a999e28120b45bf58a002ba3435a4ba2cfbc1e084a27c9c04';
const _libavifUrl =
    'https://codeload.github.com/AOMediaCodec/libavif/tar.gz/c5240fc79fe5c2407e10afd35f5505ef6333ea49';
const _libavifSha256 =
    '5e9aa73e43af8021a57d744712ee0bc145267863afb7c9b118723a15dbd4cfbf';

String _cmakePath(String path) => p.normalize(path).replaceAll('\\', '/');

bool _isTransientNetworkError(Object error) =>
    error is HandshakeException ||
    error is SocketException ||
    error is HttpException ||
    error is TimeoutException;

Future<T> _retryDownload<T>(Future<T> Function() action) async {
  const maxAttempts = 5;
  for (var attempt = 1; ; attempt++) {
    try {
      return await action();
    } catch (error) {
      if (attempt >= maxAttempts || !_isTransientNetworkError(error)) {
        rethrow;
      }
      await Future<void>.delayed(Duration(milliseconds: 600 * attempt));
    }
  }
}

Future<String> _preparePinnedArchive(
  String cacheDir, {
  required String fileName,
  required String url,
  required String expectedSha256,
}) async {
  final dir = Directory(cacheDir)..createSync(recursive: true);
  final target = File(p.join(dir.path, fileName));
  Future<bool> valid(File file) async {
    if (!file.existsSync()) return false;
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString() == expectedSha256;
  }

  if (await valid(target)) return target.path;

  final lockFile = File(p.join(dir.path, '$fileName.lock'));
  final raf = lockFile.openSync(mode: FileMode.append);
  try {
    raf.lockSync(FileLock.blockingExclusive);
    if (await valid(target)) return target.path;
    await _retryDownload(() async {
      final temp = File(
        p.join(
          dir.path,
          '.$fileName.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp',
        ),
      );
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 30)
        ..findProxy = HttpClient.findProxyFromEnvironment;
      try {
        var current = Uri.parse(url);
        HttpClientResponse? resp;
        for (var redirects = 0; redirects <= 5; redirects++) {
          if (current.scheme != 'https' || current.userInfo.isNotEmpty) {
            throw StateError('Pinned archive download requires HTTPS: $fileName');
          }
          final req = await client.getUrl(current);
          req.followRedirects = false;
          final candidate = await req.close().timeout(
            const Duration(seconds: 60),
          );
          if ([301, 302, 303, 307, 308].contains(candidate.statusCode)) {
            final location = candidate.headers.value(HttpHeaders.locationHeader);
            await candidate.drain<void>();
            if (location == null) {
              throw StateError('Redirect missing Location for $fileName');
            }
            current = current.resolve(location);
            continue;
          }
          resp = candidate;
          break;
        }
        if (resp == null) {
          throw HttpException(
            'Too many redirects downloading $fileName',
            uri: Uri.parse(url),
          );
        }
        if (resp.statusCode != HttpStatus.ok) {
          await resp.drain<void>();
          throw HttpException(
            'HTTP ${resp.statusCode} downloading $fileName',
            uri: current,
          );
        }
        final sink = temp.openWrite();
        var received = 0;
        try {
          await for (final chunk in resp.timeout(const Duration(seconds: 60))) {
            received += chunk.length;
            if (received > 100 * 1024 * 1024) {
              throw StateError('Downloaded archive exceeds size limit: $fileName');
            }
            sink.add(chunk);
          }
        } finally {
          await sink.close();
        }
        if (!await valid(temp)) {
          throw StateError('SHA-256 mismatch for downloaded $fileName');
        }
        if (target.existsSync()) target.deleteSync();
        temp.renameSync(target.path);
      } finally {
        client.close(force: true);
        if (temp.existsSync()) temp.deleteSync();
      }
    });
    return target.path;
  } finally {
    try {
      raf.unlockSync();
    } finally {
      raf.closeSync();
    }
  }
}

Future<void> main(List<String> args) => build(args, (input, output) async {
  if (!input.config.buildCodeAssets) return;
  final code = input.config.code;
  final ech = (await Isolate.resolvePackageUri(
    Uri.parse('package:ech_http/ech_http.dart'),
  ))!.resolve('../');
  final manifest = File.fromUri(
    ech.resolve('lib/src/build_support/dependencies.json'),
  );
  final roots = File.fromUri(ech.resolve('src/cacert.pem'));
  final source = Directory.fromUri(input.packageRoot.resolve('native/'));
  output.dependencies.addAll([
    manifest.uri,
    roots.uri,
    ...engineSources(source),
    for (final header in ['dart_native_api.h', 'dart_api.h'])
      File(p.join(dartInclude, header)).uri,
  ]);
  final target = dependencyTarget(
    code.targetOS,
    code.targetArchitecture,
    iosSdk: code.targetOS == OS.iOS ? code.iOS.targetSdk : null,
  );
  final sdk = await _retryDownload(
    () => preparePrebuilt(
      PrebuiltDependency.fromManifest(
        jsonDecode(manifest.readAsStringSync()),
        target,
      ),
      input.userDefines.path('binary_cache')?.toFilePath() ??
          input.outputDirectoryShared.resolve('prebuilt/').toFilePath(),
    ),
  );
  final archiveCache = input.outputDirectoryShared
      .resolve('archives/')
      .toFilePath();
  final libaomArchive = await _preparePinnedArchive(
    archiveCache,
    fileName: 'libaom-3.15.3.tar.gz',
    url: _libaomUrl,
    expectedSha256: _libaomSha256,
  );
  final libavifArchive = await _preparePinnedArchive(
    archiveCache,
    fileName: 'libavif-c5240fc79fe5c2407e10afd35f5505ef6333ea49.tar.gz',
    url: _libavifUrl,
    expectedSha256: _libavifSha256,
  );
  final out = input.outputDirectory.toFilePath();
  final dir = Directory(out)..createSync(recursive: true);
  // A byte array also works with MSVC's string-literal size limit.
  final ca = File(p.join(dir.path, 'roots.inc'));
  // The trust store ships as PEM. Each DER certificate starts with its own
  // ASN.1 length, so their decoded bytes can be concatenated without framing.
  const begin = '-----BEGIN CERTIFICATE-----';
  const end = '-----END CERTIFICATE-----';
  final blocks = (await roots.readAsString()).split(begin).skip(1);
  if (blocks.isEmpty)
    throw const FormatException('Empty root certificate bundle');
  final der = <int>[];
  for (final block in blocks) {
    final stop = block.indexOf(end);
    if (stop < 0) throw const FormatException('Incomplete root certificate');
    der.addAll(
      base64.decode(block.substring(0, stop).replaceAll(RegExp(r'\s'), '')),
    );
  }
  await ca.writeAsString(der.join(','));
  final flags = <String>[];
  var cmake = 'cmake';
  if (code.targetOS == OS.android) {
    final compiler = code.cCompiler!.compiler.toFilePath();
    var ndk = File(compiler).parent;
    while (!File(p.join(ndk.path, 'build', 'cmake', 'android.toolchain.cmake'))
        .existsSync()) {
      if (ndk.path == ndk.parent.path)
        throw StateError('Android NDK toolchain missing');
      ndk = ndk.parent;
    }
    final abi = {
      Architecture.arm: 'armeabi-v7a',
      Architecture.arm64: 'arm64-v8a',
      Architecture.x64: 'x86_64',
      Architecture.ia32: 'x86',
    }[code.targetArchitecture]!;
    final sdkCmake = Directory(p.join(ndk.parent.parent.path, 'cmake'));
    if (sdkCmake.existsSync()) {
      final binName = Platform.isWindows ? 'cmake.exe' : 'cmake';
      final installs =
          sdkCmake
              .listSync()
              .whereType<Directory>()
              .map((d) => p.join(d.path, 'bin', binName))
              .where((f) => File(f).existsSync())
              .toList()
            ..sort();
      if (installs.isNotEmpty) cmake = installs.last;
    }
    flags.addAll([
      '-G',
      'Ninja',
      if (p.isAbsolute(cmake))
        '-DCMAKE_MAKE_PROGRAM=${_cmakePath(p.join(p.dirname(cmake), Platform.isWindows ? 'ninja.exe' : 'ninja'))}',
      '-DCMAKE_TOOLCHAIN_FILE=${_cmakePath(p.join(ndk.path, 'build', 'cmake', 'android.toolchain.cmake'))}',
      '-DANDROID_ABI=$abi',
      '-DANDROID_PLATFORM=android-${code.android.targetNdkApi}',
      '-DANDROID_STL=c++_static',
    ]);
  } else if (code.targetOS == OS.windows) {
    // Flutter's Visual Studio workload includes CMake even if cmake.exe
    // is not on the invoking shell's PATH.
    final compiler = code.cCompiler?.compiler;
    if (compiler != null) {
      var dir = File.fromUri(compiler).parent;
      while (dir.path != dir.parent.path) {
        final candidate = File(
          p.joinAll([
            dir.path,
            'Common7',
            'IDE',
            'CommonExtensions',
            'Microsoft',
            'CMake',
            'CMake',
            'bin',
            'cmake.exe',
          ]),
        );
        if (candidate.existsSync()) {
          cmake = candidate.path;
          break;
        }
        dir = dir.parent;
      }
    }
    flags.addAll([
      '-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded',
      '-DCMAKE_CONFIGURATION_TYPES=Release',
      '-A',
      code.targetArchitecture == Architecture.arm64 ? 'ARM64' : 'x64',
    ]);
  } else if (code.targetOS == OS.macOS || code.targetOS == OS.iOS) {
    flags.add(
      '-DCMAKE_OSX_ARCHITECTURES=${code.targetArchitecture == Architecture.arm64 ? 'arm64' : 'x86_64'}',
    );
    if (code.targetOS == OS.iOS) {
      flags.addAll([
        '-DCMAKE_SYSTEM_NAME=iOS',
        '-DCMAKE_OSX_SYSROOT=${code.iOS.targetSdk == IOSSdk.iPhoneOS ? 'iphoneos' : 'iphonesimulator'}',
      ]);
    }
  }
  final buildDir = shortNativeBuildDir(
    p.join(out, 'build'),
    out,
    const ['cmake'],
  );
  flags.addAll(
    await buildNativeEngines(
      code,
      source,
      input.outputDirectoryShared.toFilePath(),
    ),
  );
  Future<void> run(List<String> arguments) async {
    final result = await Process.run(cmake, arguments);
    if (result.exitCode != 0) {
      throw StateError(
        '$cmake ${arguments.join(' ')} exited with ${result.exitCode}\n'
        '${result.stdout}\n${result.stderr}',
      );
    }
  }

  await run([
    '-S',
    source.path,
    '-B',
    buildDir,
    '-DCMAKE_BUILD_TYPE=Release',
    '-DEH_DEPS_ROOT=${_cmakePath(sdk)}',
    '-DEH_OUT=${_cmakePath(out)}',
    '-DEH_LIBAOM_URL=${_cmakePath(libaomArchive)}',
    '-DEH_LIBAVIF_URL=${_cmakePath(libavifArchive)}',
    ...flags,
  ]);
  final targets = ['ehviewer_tls', 'eh2pdf_avif', 'eh2pdf_pdf', 'eh2pdf_http'];
  await run([
    '--build',
    buildDir,
    '--config',
    'Release',
    '--parallel',
    '4',
    '--target',
    ...targets,
  ]);
  for (final target in targets) {
    output.assets.code.add(
      CodeAsset(
        package: input.packageName,
        name: target,
        linkMode: DynamicLoadingBundled(),
        file: File(p.join(out, code.targetOS.dylibFileName(target))).uri,
      ),
    );
  }
});
