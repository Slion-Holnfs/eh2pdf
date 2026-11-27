import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/services.dart';

import 'windows_network_route.dart';

const _portName = 'org.slion.eh2pdf/network-route';
const _channel = MethodChannel('org.slion.eh2pdf/network');

/// Source and download isolates ask the application isolate for the OS route.
/// Only scheme, hostname and port cross this channel.
void installNetworkRouteClient() {
  SystemRoutes.broker = IsolateNameServer.lookupPortByName(_portName);
}

void startNetworkRouteService() {
  final port = ReceivePort();
  IsolateNameServer.removePortNameMapping(_portName);
  IsolateNameServer.registerPortWithName(port.sendPort, _portName);
  final windowsCache =
      <String, ({DateTime expires, Future<SystemNetworkRoute> route})>{};
  port.listen((message) async {
    final request = message as List;
    final reply = request[0] as SendPort;
    final origin = Uri.parse(request[1] as String);
    try {
      if (Platform.isWindows) {
        final now = DateTime.now();
        final key = origin.origin;
        final hit = windowsCache[key];
        if (hit == null || !now.isBefore(hit.expires)) {
          if (windowsCache.length >= 64) {
            windowsCache.remove(windowsCache.keys.first);
          }
          windowsCache[key] = (
            expires: now.add(const Duration(seconds: 6)),
            route: windowsNetworkRoute(origin),
          );
        }
        reply.send(await windowsCache[key]!.route);
      } else if (Platform.isAndroid || Platform.isLinux) {
        final native = await _channel.invokeMapMethod<String, Object?>(
          'route',
          origin.origin,
        );
        final raw = native?['proxy'] as String?;
        final proxy = raw?.startsWith('socks://') == true
            ? 'socks5h://${raw!.substring(8)}'
            : raw;
        reply.send((
          network: '${native?['network'] ?? 'system'}',
          vpn: native?['vpn'] == true,
          proxy: proxy == null || proxy.startsWith('direct:') ? null : proxy,
        ));
      } else {
        reply.send((
          network: 'environment',
          vpn: false,
          proxy: SystemRoutes.environmentProxy(origin),
        ));
      }
    } catch (_) {
      reply.send((
        network: 'environment',
        vpn: false,
        proxy: SystemRoutes.environmentProxy(origin),
      ));
    }
  });
  installNetworkRouteClient();
}
