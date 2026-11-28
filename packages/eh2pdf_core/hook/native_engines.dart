import 'dart:io';

import 'package:code_assets/code_assets.dart';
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

// cgo splits CC and CGO_*FLAGS into words, including on Windows.
String _goWord(String value) =>
    value.contains(RegExp(r'\s')) ? '"$value"' : value;

Future<List<String>> buildNativeEngines(
  CodeConfig code,
  Directory source,
  String out,
  String shared,
) async {
  final arch = code.targetArchitecture;
  final os = code.targetOS;
  final (goArch, rustArch) = switch (arch) {
    Architecture.arm64 => ('arm64', 'aarch64'),
    Architecture.arm => ('arm', 'armv7'),
    Architecture.ia32 => ('386', 'i686'),
    Architecture.x64 => ('amd64', 'x86_64'),
    Architecture.riscv64 => ('riscv64', 'riscv64gc'),
    _ => throw UnsupportedError('Native engine architecture $arch'),
  };
  final iosSim = os == OS.iOS && code.iOS.targetSdk == IOSSdk.iPhoneSimulator;
  final (goOS, suffix) = switch (os) {
    OS.android => (
      'android',
      arch == Architecture.arm ? 'linux-androideabi' : 'linux-android',
    ),
    OS.linux => (
      'linux',
      arch == Architecture.arm
          ? 'unknown-linux-gnueabihf'
          : 'unknown-linux-gnu',
    ),
    OS.windows => ('windows', 'pc-windows-msvc'),
    OS.macOS => ('darwin', 'apple-darwin'),
    OS.iOS => (
      'ios',
      iosSim && arch == Architecture.arm64 ? 'apple-ios-sim' : 'apple-ios',
    ),
    _ => throw UnsupportedError('Native engine platform $os'),
  };
  final triple = '$rustArch-$suffix';
  final workers = Platform.numberOfProcessors.clamp(1, 4).toString();
  final goEnv = <String, String>{
    'GOOS': goOS,
    'GOARCH': goArch,
    'CGO_ENABLED': '1',
    'CGO_CPPFLAGS': [
      if (Platform.environment['CGO_CPPFLAGS'] case final String flags) flags,
      _goWord('-I$dartInclude'),
    ].join(' '),
  };
  final rustEnv = <String, String>{};
  final cargoDir = p.join(shared, 'cargo', triple);
  final goLdFlags = ['-s', '-w'];
  if (os == OS.android) {
    final bin = p.dirname(code.cCompiler!.compiler.toFilePath());
    final ext = Platform.isWindows ? '.exe' : '';
    final ndkTriple = arch == Architecture.arm
        ? 'armv7a-linux-androideabi'
        : triple;
    final targetFlag = '--target=$ndkTriple${code.android.targetNdkApi}';
    final cc = p.join(bin, 'clang$ext');
    goEnv['CC'] = '${_goWord(cc)} $targetFlag';
    if (arch == Architecture.arm) goEnv['GOARM'] = '7';
    goLdFlags.add(
      '-extldflags=-Wl,-z,max-page-size=16384,-soname,libgo_http.so'
      '${code.android.targetNdkApi >= 23 ? ',--pack-dyn-relocs=android' : ''}',
    );
    rustEnv.addAll({
      'CC_$triple': cc,
      'CXX_$triple': p.join(bin, 'clang++$ext'),
      'AR_$triple': p.join(bin, 'llvm-ar$ext'),
      'CFLAGS_$triple': targetFlag,
      'CXXFLAGS_$triple': targetFlag,
    });
  } else if (os == OS.windows) {
    // Rust and the Flutter runner use MSVC. cgo requires a GNU-style C compiler.
    goEnv['CC'] = Platform.environment['CC'] ?? '$rustArch-w64-mingw32-gcc';
  } else if (os == OS.macOS || os == OS.iOS) {
    final sdk = os == OS.macOS
        ? 'macosx'
        : iosSim
        ? 'iphonesimulator'
        : 'iphoneos';
    final path = await Process.run('xcrun', ['--sdk', sdk, '--show-sdk-path']);
    if (path.exitCode != 0) throw StateError('xcrun: ${path.stderr}');
    final sysroot = path.stdout.toString().trim();
    final clangArch = arch == Architecture.arm64 ? 'arm64' : 'x86_64';
    final version = os == OS.macOS
        ? code.macOS.targetVersion
        : code.iOS.targetVersion;
    final platform = os == OS.macOS
        ? 'macosx'
        : iosSim
        ? 'ios-simulator'
        : 'iphoneos';
    final flags =
        '-arch $clangArch -isysroot ${_goWord(sysroot)} -m$platform-version-min=$version.0';
    goEnv.addAll({'CC': 'clang', 'CGO_CFLAGS': flags, 'CGO_LDFLAGS': flags});
    rustEnv['SDKROOT'] = sysroot;
    rustEnv[os == OS.macOS
            ? 'MACOSX_DEPLOYMENT_TARGET'
            : 'IPHONEOS_DEPLOYMENT_TARGET'] =
        '$version.0';
  } else if (code.cCompiler case final compiler?) {
    final cc = compiler.compiler.toFilePath();
    goEnv['CC'] = _goWord(cc);
    rustEnv['CC_$triple'] = cc;
    rustEnv['AR_$triple'] = compiler.archiver.toFilePath();
    if (Platform.environment['CXX'] case final String cxx) {
      rustEnv['CXX_$triple'] = cxx;
    }
  }

  final goDir = p.join(source.path, 'go_http');
  if (os == OS.linux || os == OS.android) {
    // A small embedded Go heap sparsely touches its arenas. On THP=always,
    // each such touch can otherwise charge the Flutter process a 2 MiB page.
    // Use cmd/go's own linker default and keep every module compatibility
    // setting. An explicit GODEBUG in the host still takes precedence.
    final result = await Process.run(
      'go',
      ['list', '-f', '{{.DefaultGODEBUG}}', '.'],
      workingDirectory: goDir,
      environment: goEnv,
    );
    if (result.exitCode != 0) throw StateError('go list: ${result.stderr}');
    final defaults = result.stdout.toString().trim();
    goLdFlags.add(
      '-X=runtime.godebugDefault=${[if (defaults.isNotEmpty) defaults, 'disablethp=1'].join(',')}',
    );
  }

  final goArchive = os == OS.iOS;
  final goFile = p.join(
    out,
    goArchive ? 'go_http.a' : os.dylibFileName('go_http'),
  );
  await _run(
    'go',
    [
      'build',
      '-p',
      workers,
      '-trimpath',
      '-buildvcs=false',
      '-buildmode=${goArchive ? "c-archive" : "c-shared"}',
      '-ldflags',
      goLdFlags.join(' '),
      '-o',
      goFile,
      '.',
    ],
    goDir,
    goEnv,
  );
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
    p.join(source.path, 'rust_pdf'),
    rustEnv,
  );
  final archive = os == OS.windows ? 'eh2pdf_engine.lib' : 'libeh2pdf_engine.a';
  return [
    '-DEH_RUST_PDF=${p.join(cargoDir, triple, "release", archive)}',
    if (goArchive) '-DEH_GO_ARCHIVE=$goFile',
  ];
}
