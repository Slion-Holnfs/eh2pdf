import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:ffi/ffi.dart';

final class _UserConfig extends Struct {
  @Int32()
  external int autoDetect;
  external Pointer<Utf16> script;
  external Pointer<Utf16> proxy;
  external Pointer<Utf16> bypass;
}

final class _AutoOptions extends Struct {
  @Uint32()
  external int flags;
  @Uint32()
  external int detectFlags;
  external Pointer<Utf16> script;
  external Pointer<Void> reserved;
  @Uint32()
  external int reservedFlags;
  @Int32()
  external int autoLogon;
}

final class _ProxyInfo extends Struct {
  @Uint32()
  external int access;
  external Pointer<Utf16> proxy;
  external Pointer<Utf16> bypass;
}

String? windowsProxyFor(Uri origin, String servers, String bypass) {
  for (final entry in bypass.toLowerCase().split(RegExp(r'[;\s]+'))) {
    if (entry.isEmpty) continue;
    if (entry == '<local>' &&
        !origin.host.contains('.') &&
        !origin.host.contains(':')) {
      return null;
    }
    final pattern = RegExp(
      '^${entry.split('*').map(RegExp.escape).join('.*')}\$',
    );
    final host = origin.host.contains(':') ? '[${origin.host}]' : origin.host;
    if (pattern.hasMatch(host) || pattern.hasMatch('$host:${origin.port}')) {
      return null;
    }
  }
  String? universal, selected, socks;
  for (final entry in servers.split(RegExp(r'[;\s]+'))) {
    if (entry.isEmpty) continue;
    final pair = entry.split('=');
    if (pair.length == 1) {
      universal ??= entry;
    } else if (pair.first.toLowerCase() == origin.scheme) {
      selected ??= pair[1];
    } else if (pair.first.toLowerCase() == 'socks') {
      socks ??= 'socks5h://${pair[1]}';
    }
  }
  final raw = selected ?? universal ?? socks;
  if (raw == null || raw.isEmpty) return null;
  final url = Uri.tryParse(raw.contains('://') ? raw : 'http://$raw');
  return url != null &&
          url.host.isNotEmpty &&
          const {'http', 'https', 'socks5', 'socks5h'}.contains(url.scheme)
      ? url.toString()
      : null;
}

String? _lookup(Uri origin) {
  final win = DynamicLibrary.open('winhttp.dll');
  final read = win
      .lookupFunction<
        Int32 Function(Pointer<_UserConfig>),
        int Function(Pointer<_UserConfig>)
      >('WinHttpGetIEProxyConfigForCurrentUser');
  final globalFree = DynamicLibrary.open('kernel32.dll')
      .lookupFunction<
        Pointer<Void> Function(Pointer<Void>),
        Pointer<Void> Function(Pointer<Void>)
      >('GlobalFree');
  String str(Pointer<Utf16> pointer) =>
      pointer == nullptr ? '' : pointer.toDartString();
  void release(Pointer<Utf16> pointer) {
    if (pointer != nullptr) globalFree(pointer.cast());
  }

  return using((arena) {
    final config = arena<_UserConfig>();
    if (read(config) == 0) return SystemRoutes.environmentProxy(origin);
    final cfg = config.ref;
    try {
      if (cfg.script != nullptr || cfg.autoDetect != 0) {
        final open = win
            .lookupFunction<
              Pointer<Void> Function(
                Pointer<Utf16>,
                Uint32,
                Pointer<Utf16>,
                Pointer<Utf16>,
                Uint32,
              ),
              Pointer<Void> Function(
                Pointer<Utf16>,
                int,
                Pointer<Utf16>,
                Pointer<Utf16>,
                int,
              )
            >('WinHttpOpen');
        final close = win
            .lookupFunction<
              Int32 Function(Pointer<Void>),
              int Function(Pointer<Void>)
            >('WinHttpCloseHandle');
        final query = win
            .lookupFunction<
              Int32 Function(
                Pointer<Void>,
                Pointer<Utf16>,
                Pointer<_AutoOptions>,
                Pointer<_ProxyInfo>,
              ),
              int Function(
                Pointer<Void>,
                Pointer<Utf16>,
                Pointer<_AutoOptions>,
                Pointer<_ProxyInfo>,
              )
            >('WinHttpGetProxyForUrl');
        final timeouts = win
            .lookupFunction<
              Int32 Function(Pointer<Void>, Int32, Int32, Int32, Int32),
              int Function(Pointer<Void>, int, int, int, int)
            >('WinHttpSetTimeouts');
        final session = open(
          'EH To PDF'.toNativeUtf16(allocator: arena),
          1,
          nullptr,
          nullptr,
          0,
        );
        if (session != nullptr) {
          final opts = arena<_AutoOptions>();
          final info = arena<_ProxyInfo>();
          try {
            timeouts(session, 2000, 2000, 2000, 2000);
            opts.ref.flags =
                (cfg.autoDetect != 0 ? 1 : 0) | (cfg.script != nullptr ? 2 : 0);
            opts.ref.detectFlags = cfg.autoDetect != 0 ? 3 : 0;
            opts.ref.script = cfg.script;
            if (query(
                  session,
                  origin.origin.toNativeUtf16(allocator: arena),
                  opts,
                  info,
                ) !=
                0) {
              return windowsProxyFor(
                origin,
                str(info.ref.proxy),
                str(info.ref.bypass),
              );
            }
          } finally {
            release(info.ref.proxy);
            release(info.ref.bypass);
            close(session);
          }
        }
      }
      if (cfg.proxy == nullptr) return SystemRoutes.environmentProxy(origin);
      return windowsProxyFor(origin, str(cfg.proxy), str(cfg.bypass));
    } finally {
      release(cfg.script);
      release(cfg.proxy);
      release(cfg.bypass);
    }
  });
}

Future<SystemNetworkRoute> windowsNetworkRoute(Uri origin) async {
  // WPAD/PAC can perform blocking I/O; keep it off the Flutter thread.
  final proxy = await Isolate.run(() => _lookup(origin));
  final interfaces = await NetworkInterface.list();
  final network = Object.hashAll([
    for (final nic in interfaces) ...[
      nic.name,
      ...nic.addresses.map((a) => a.address),
    ],
  ]);
  return (network: '$network', proxy: proxy, vpn: false);
}
