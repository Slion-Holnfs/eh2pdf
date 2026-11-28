import 'dart:convert';
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// The Dart SDK runs the hook on the host even when building for a phone.
String get dartInclude =>
    p.join(p.dirname(p.dirname(Platform.resolvedExecutable)), 'include');

Iterable<Uri> engineSources(Directory directory) sync* {
  for (final entry in directory.listSync(followLinks: false)) {
    if (entry is Directory) {
      if (p.basename(entry.path) != 'target') yield* engineSources(entry);
    } else if (entry is File) {
      yield entry.uri;
    }
  }
}

Future<void> _run(
  String tool,
  List<String> arguments,
  String cwd,
  Map<String, String> environment,
) async {
  final result = await Process.run(
    tool,
    arguments,
    workingDirectory: cwd,
    environment: environment,
  );
  if (result.exitCode != 0) {
    throw StateError(
      '$tool exited with ${result.exitCode}\n${result.stdout}\n${result.stderr}',
    );
  }
}

/// Keep Cargo/CMake intermediate trees short when the workspace sits on a
/// 260-char MAX_PATH mount (Windows or VMware hgfs). Final build outputs still
/// land inside the hook's `out` directory.
String shortNativeBuildDir(String preferred, String scope, List<String> parts) {
  final candidate = p.joinAll([
    Directory.systemTemp.path,
    'eh2pdf-native',
    sha256.convert(utf8.encode(scope)).toString().substring(0, 12),
    ...parts,
  ]);
  return preferred.length > 75 && candidate.length < preferred.length
      ? candidate
      : preferred;
}

Future<List<String>> buildNativeEngines(
  CodeConfig code,
  Directory source,
  String shared,
) async {
  final arch = code.targetArchitecture;
  final os = code.targetOS;
  final rustArch = switch (arch) {
    Architecture.arm64 => 'aarch64',
    Architecture.arm => 'armv7',
    Architecture.ia32 => 'i686',
    Architecture.x64 => 'x86_64',
    Architecture.riscv64 => 'riscv64gc',
    _ => throw UnsupportedError('Native engine architecture $arch'),
  };
  final iosSim = os == OS.iOS && code.iOS.targetSdk == IOSSdk.iPhoneSimulator;
  final suffix = switch (os) {
    OS.android =>
      arch == Architecture.arm ? 'linux-androideabi' : 'linux-android',
    OS.linux =>
      arch == Architecture.arm
          ? 'unknown-linux-gnueabihf'
          : 'unknown-linux-gnu',
    OS.windows => 'pc-windows-msvc',
    OS.macOS => 'apple-darwin',
    OS.iOS =>
      iosSim && arch == Architecture.arm64 ? 'apple-ios-sim' : 'apple-ios',
    _ => throw UnsupportedError('Native engine platform $os'),
  };
  final triple = '$rustArch-$suffix';
  final workers = Platform.numberOfProcessors.clamp(1, 4).toString();
  final rustEnv = <String, String>{};
  final cargoDir = shortNativeBuildDir(
    p.join(shared, 'cargo', triple),
    shared,
    ['cargo', triple],
  );
  if (os == OS.android) {
    final bin = p.dirname(code.cCompiler!.compiler.toFilePath());
    final ext = Platform.isWindows ? '.exe' : '';
    final ndkTriple = arch == Architecture.arm
        ? 'armv7a-linux-androideabi'
        : triple;
    final targetFlag = '--target=$ndkTriple${code.android.targetNdkApi}';
    rustEnv.addAll({
      'CC_$triple': p.join(bin, 'clang$ext'),
      'CXX_$triple': p.join(bin, 'clang++$ext'),
      'AR_$triple': p.join(bin, 'llvm-ar$ext'),
      'CFLAGS_$triple': targetFlag,
      'CXXFLAGS_$triple': targetFlag,
    });
  } else if (os == OS.macOS || os == OS.iOS) {
    final sdk = os == OS.macOS
        ? 'macosx'
        : iosSim
        ? 'iphonesimulator'
        : 'iphoneos';
    final path = await Process.run('xcrun', ['--sdk', sdk, '--show-sdk-path']);
    if (path.exitCode != 0) throw StateError('xcrun: ${path.stderr}');
    rustEnv['SDKROOT'] = path.stdout.toString().trim();
    final version = os == OS.macOS
        ? code.macOS.targetVersion
        : code.iOS.targetVersion;
    rustEnv[os == OS.macOS
            ? 'MACOSX_DEPLOYMENT_TARGET'
            : 'IPHONEOS_DEPLOYMENT_TARGET'] =
        '$version.0';
  } else if (code.cCompiler case final compiler? when os != OS.windows) {
    rustEnv['CC_$triple'] = compiler.compiler.toFilePath();
    rustEnv['AR_$triple'] = compiler.archiver.toFilePath();
    if (Platform.environment['CXX'] case final String cxx) {
      rustEnv['CXX_$triple'] = cxx;
    }
  }
  final flags = ['-DEH_DART_INCLUDE=$dartInclude'];
  for (final (directory, library, variable) in [
    ('rust_pdf', 'eh2pdf_engine', 'EH_RUST_PDF'),
    ('rust_http', 'eh2pdf_http', 'EH_RUST_HTTP'),
  ]) {
    await _run(
      'cargo',
      [
        'build',
        '--locked',
        '--release',
        '--target',
        triple,
        '--target-dir',
        cargoDir,
        '--jobs',
        Platform.environment['CARGO_BUILD_JOBS'] ?? workers,
      ],
      p.join(source.path, directory),
      rustEnv,
    );
    final filename = os == OS.windows ? '$library.lib' : 'lib$library.a';
    flags.add('-D$variable=${p.join(cargoDir, triple, "release", filename)}');
  }
  return flags;
}
