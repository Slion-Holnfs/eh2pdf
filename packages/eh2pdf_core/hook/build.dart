import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:code_assets/code_assets.dart';
// Reuse the checksums, extraction and locking of the same TLS SDK as ECH.
// ignore: implementation_imports
import 'package:ech_http/src/build_support/prebuilt.dart';
import 'package:hooks/hooks.dart';
import 'package:path/path.dart' as p;

import 'native_engines.dart';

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
  final sdk = await preparePrebuilt(
    PrebuiltDependency.fromManifest(
      jsonDecode(await manifest.readAsString()),
      target,
    ),
    input.userDefines.path('binary_cache')?.toFilePath() ??
        input.outputDirectoryShared.resolve('prebuilt/').toFilePath(),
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
        '-DCMAKE_MAKE_PROGRAM=${p.join(p.dirname(cmake), Platform.isWindows ? 'ninja.exe' : 'ninja')}',
      '-DCMAKE_TOOLCHAIN_FILE=${ndk.path}/build/cmake/android.toolchain.cmake',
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
    flags.add('-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded');
    flags.addAll([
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
    if (result.exitCode != 0)
      throw StateError('${result.stdout}\n${result.stderr}');
  }

  await run([
    '-S',
    source.path,
    '-B',
    buildDir,
    '-DCMAKE_BUILD_TYPE=Release',
    '-DEH_DEPS_ROOT=$sdk',
    '-DEH_OUT=$out',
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
