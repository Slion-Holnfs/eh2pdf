import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Only the DNS records needed to choose an HTTPS connection. Addresses and
/// service parameters are accepted only from the question's answer chain.
class DirectDnsAnswer {
  DirectDnsAnswer(
    this.addresses,
    this.ttl, {
    this.alias,
    this.ech,
    this.target,
  });
  final List<InternetAddress> addresses;
  final int ttl;
  final String? alias, ech, target;
}

Uint8List directDnsQuestion(String host, int type, int id) {
  final bytes = BytesBuilder()
    ..add([id >> 8, id & 255, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0]);
  for (final label in host.split('.')) {
    final encoded = ascii.encode(label);
    if (encoded.isEmpty ||
        encoded.length > 63 ||
        bytes.length + encoded.length > 265) {
      throw const FormatException('Invalid DNS name');
    }
    bytes.add([encoded.length, ...encoded]);
  }
  return (bytes..add([0, type >> 8, type & 255, 0, 1])).takeBytes();
}

class _Reader {
  _Reader(this.data) : bytes = ByteData.sublistView(data);
  final Uint8List data;
  final ByteData bytes;
  int pos = 0;

  void need(int n, [int? end]) {
    if (pos + n > (end ?? data.length))
      throw const FormatException('Truncated DNS record');
  }

  int u16() {
    need(2);
    final value = bytes.getUint16(pos);
    pos += 2;
    return value;
  }

  String name([int? end]) {
    var cursor = pos, jumped = false, length = 0;
    final labels = <String>[];
    final visited = <int>{};
    while (true) {
      final limit = jumped ? data.length : end ?? data.length;
      if (cursor >= limit || !visited.add(cursor) || visited.length > 128) {
        throw const FormatException('Invalid DNS name pointer');
      }
      final size = data[cursor++];
      if (size == 0) {
        if (!jumped) pos = cursor;
        return labels.join('.').toLowerCase();
      }
      if (size & 0xc0 == 0xc0) {
        if (cursor >= limit)
          throw const FormatException('Truncated DNS name pointer');
        if (!jumped) pos = cursor + 1;
        final offset = ((size & 0x3f) << 8) | data[cursor];
        if (offset >= cursor - 1)
          throw const FormatException('Invalid DNS compression');
        cursor = offset;
        jumped = true;
        continue;
      }
      length += size + 1;
      if (size > 63 || cursor + size > limit || length > 254)
        throw const FormatException('Invalid DNS label');
      final label = ascii.decode(data.sublist(cursor, cursor + size));
      if (label.contains('.')) throw const FormatException('Invalid DNS label');
      labels.add(label);
      cursor += size;
    }
  }
}

DirectDnsAnswer parseDirectDns(
  Uint8List packet,
  String host,
  int type,
  int id,
) {
  final r = _Reader(packet);
  final transaction = r.u16(),
      flags = r.u16(),
      questions = r.u16(),
      count = r.u16();
  // Require a full recursive DNS response to the exact question we submitted.
  if (transaction != id || flags & 0xfa00 != 0x8000 || questions != 1) {
    throw const FormatException('Unexpected DNS reply');
  }
  r.need(4);
  r.pos += 4;
  if (r.name() != host || r.u16() != type || r.u16() != 1)
    throw const FormatException('Mismatched DNS question');
  final status = flags & 15;
  if (status == 3) return DirectDnsAnswer([], 0);
  // A resolver can explicitly decline the optional HTTPS RR while still
  // serving address records. Transport errors and malformed answers propagate.
  if (type == 65 && (status == 4 || status == 5)) {
    return DirectDnsAnswer([], 0);
  }
  if (status != 0) throw const HttpException('DNS resolution failed');
  final records = <({String owner, int kind, int ttl, int start, int end})>[];
  for (var i = 0; i < count; i++) {
    final owner = r.name(), kind = r.u16(), klass = r.u16();
    r.need(6);
    final ttl = r.bytes.getUint32(r.pos);
    r.pos += 4;
    final length = r.u16();
    r.need(length);
    if (klass == 1)
      records.add((
        owner: owner,
        kind: kind,
        ttl: ttl,
        start: r.pos,
        end: r.pos + length,
      ));
    r.pos += length;
  }
  var owner = host, ttl = 300;
  final seen = <String>{};
  while (true) {
    if (!seen.add(owner) || seen.length > 12)
      throw const FormatException('DNS alias loop');
    final cname = records
        .where((e) => e.owner == owner && e.kind == 5)
        .firstOrNull;
    if (cname == null) break;
    r.pos = cname.start;
    owner = r.name(cname.end);
    if (r.pos != cname.end) throw const FormatException('Invalid CNAME');
    if (cname.ttl < ttl) ttl = cname.ttl;
  }
  final matching = records.where((e) => e.owner == owner && e.kind == type);
  if (matching.isEmpty)
    return DirectDnsAnswer([], ttl, alias: owner == host ? null : owner);
  final addresses = <InternetAddress>[];
  var bestPriority = 65536, incompatibleEch = false;
  String? config, target;
  for (final rr in matching) {
    if (rr.ttl < ttl) ttl = rr.ttl;
    r.pos = rr.start;
    if (type != 65) {
      final length = type == 1 ? 4 : 16;
      if (rr.end - rr.start != length)
        throw const FormatException('Invalid DNS address');
      addresses.add(
        InternetAddress.fromRawAddress(
          Uint8List.sublistView(packet, rr.start, rr.end),
        ),
      );
      continue;
    }
    r.need(3, rr.end);
    final priority = r.u16(), service = r.name(rr.end);
    if (priority == 0 && service.isNotEmpty)
      return DirectDnsAnswer([], ttl, alias: service);
    if (priority == 0) continue;
    final params = _serviceParameters(r, rr.end);
    if (!params.compatible) {
      incompatibleEch |= params.ech != null;
      continue;
    }
    // Prefer a compatible ECH binding. Lower priority wins within a group.
    if (config != null && params.ech == null) continue;
    if ((config == null) == (params.ech == null) && priority >= bestPriority)
      continue;
    bestPriority = priority;
    config = params.ech;
    target = service.isEmpty ? owner : service;
    addresses
      ..clear()
      ..addAll(params.hints);
  }
  if (bestPriority == 65536 && incompatibleEch) {
    throw const HandshakeException('No compatible HTTPS service for ECH');
  }
  return DirectDnsAnswer(addresses, ttl, ech: config, target: target);
}

({bool compatible, String? ech, List<InternetAddress> hints})
_serviceParameters(_Reader r, int limit) {
  final mandatory = <int>{}, keys = <int>{}, hints = <InternetAddress>[];
  bool http1 = false, supportedPort = true;
  String? ech;
  var previous = -1;
  while (r.pos < limit) {
    r.need(4, limit);
    final key = r.u16(), size = r.u16();
    if (key <= previous)
      throw const FormatException('Unsorted HTTPS parameters');
    previous = key;
    keys.add(key);
    r.need(size, limit);
    final end = r.pos + size;
    switch (key) {
      case 0: // mandatory
        if (size == 0 || size.isOdd)
          throw const FormatException('Invalid mandatory keys');
        while (r.pos < end) {
          mandatory.add(r.u16());
        }
      case 1: // alpn
        while (r.pos < end) {
          final length = r.data[r.pos++];
          if (length == 0) throw const FormatException('Empty ALPN identifier');
          r.need(length, end);
          if (ascii.decode(
                r.data.sublist(r.pos, r.pos + length),
                allowInvalid: true,
              ) ==
              'http/1.1')
            http1 = true;
          r.pos += length;
        }
      case 2: // no-default-alpn
        if (size != 0) throw const FormatException('Invalid no-default-alpn');
      case 3: // port
        if (size != 2) throw const FormatException('Invalid HTTPS port');
        supportedPort = r.u16() == 443;
      case 4 || 6: // ipv4hint / ipv6hint
        final width = key == 4 ? 4 : 16;
        if (size == 0 || size % width != 0)
          throw const FormatException('Invalid HTTPS address hint');
        for (var i = r.pos; i < end; i += width) {
          hints.add(
            InternetAddress.fromRawAddress(
              Uint8List.sublistView(r.data, i, i + width),
            ),
          );
        }
      case 5: // ech
        if (size < 6 || r.bytes.getUint16(r.pos) != size - 2)
          throw const FormatException('Invalid ECHConfigList');
        ech = base64.encode(Uint8List.sublistView(r.data, r.pos, end));
    }
    r.pos = end;
  }
  final compatible =
      supportedPort &&
      (http1 || !keys.contains(2)) &&
      mandatory.every((key) => key >= 1 && key <= 6 && keys.contains(key));
  return (compatible: compatible, ech: ech, hints: hints);
}
