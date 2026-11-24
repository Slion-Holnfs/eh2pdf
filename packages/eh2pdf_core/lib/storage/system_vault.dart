import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

// libsecret's non-variadic API works in a Flutter desktop client and a Dart CLI.
Uint8List systemSecret(String id, Uint8List? value) => using((arena) {
      final glib = DynamicLibrary.open('libglib-2.0.so.0');
      final lib = DynamicLibrary.open('libsecret-1.so.0');
      final tableNew = glib.lookupFunction<
          Pointer<Void> Function(Pointer<Void>, Pointer<Void>),
          Pointer<Void> Function(
              Pointer<Void>, Pointer<Void>)>('g_hash_table_new');
      final insert = glib.lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Void>),
          int Function(Pointer<Void>, Pointer<Utf8>,
              Pointer<Void>)>('g_hash_table_insert');
      final unref = glib.lookupFunction<Void Function(Pointer<Void>),
          void Function(Pointer<Void>)>('g_hash_table_unref');
      final freeErr = glib.lookupFunction<Void Function(Pointer<Void>),
          void Function(Pointer<Void>)>('g_error_free');
      final schemaNew = lib.lookupFunction<
          Pointer<Void> Function(Pointer<Utf8>, Int32, Pointer<Void>),
          Pointer<Void> Function(
              Pointer<Utf8>, int, Pointer<Void>)>('secret_schema_newv');
      final freeSchema = lib.lookupFunction<Void Function(Pointer<Void>),
          void Function(Pointer<Void>)>('secret_schema_unref');
      final hash = glib.lookup<Void>('g_str_hash'),
          equal = glib.lookup<Void>('g_str_equal');
      final types = tableNew(hash, equal), attrs = tableNew(hash, equal);
      final field = 'vault'.toNativeUtf8(allocator: arena);
      insert(types, field, nullptr); // SECRET_SCHEMA_ATTRIBUTE_STRING
      insert(attrs, field, id.toNativeUtf8(allocator: arena).cast());
      final schema = schemaNew(
          'org.slion.eh2pdf.Vault'.toNativeUtf8(allocator: arena), 0, types);
      final error = arena<Pointer<Void>>();
      try {
        if (value != null) {
          final store = lib.lookupFunction<
              Int32 Function(
                  Pointer<Void>,
                  Pointer<Void>,
                  Pointer<Utf8>,
                  Pointer<Utf8>,
                  Pointer<Utf8>,
                  Pointer<Void>,
                  Pointer<Pointer<Void>>),
              int Function(
                  Pointer<Void>,
                  Pointer<Void>,
                  Pointer<Utf8>,
                  Pointer<Utf8>,
                  Pointer<Utf8>,
                  Pointer<Void>,
                  Pointer<Pointer<Void>>)>('secret_password_storev_sync');
          final ok = store(
              schema,
              attrs,
              nullptr,
              'EH To PDF'.toNativeUtf8(allocator: arena),
              base64Encode(value).toNativeUtf8(allocator: arena),
              nullptr,
              error);
          if (ok == 0) throw StateError('Secret Service unavailable');
          return value;
        }
        final lookup = lib.lookupFunction<
            Pointer<Utf8> Function(Pointer<Void>, Pointer<Void>, Pointer<Void>,
                Pointer<Pointer<Void>>),
            Pointer<Utf8> Function(Pointer<Void>, Pointer<Void>, Pointer<Void>,
                Pointer<Pointer<Void>>)>('secret_password_lookupv_sync');
        final password = lookup(schema, attrs, nullptr, error);
        if (password == nullptr)
          throw StateError('Secret Service item unavailable');
        try {
          return base64Decode(password.toDartString());
        } finally {
          lib.lookupFunction<Void Function(Pointer<Utf8>),
              void Function(Pointer<Utf8>)>('secret_password_free')(password);
        }
      } finally {
        if (error.value != nullptr) freeErr(error.value);
        freeSchema(schema);
        unref(attrs);
        unref(types);
      }
    });

Future<Uint8List> windowsProtect(String operation, Uint8List input) async {
  final method = operation == 'wrap' ? 'Protect' : 'Unprotect';
  final systemRoot = Platform.environment['SystemRoot'] ?? r'C:\Windows';
  final process = await Process.start(
      '$systemRoot\\System32\\WindowsPowerShell\\v1.0\\powershell.exe', [
    '-NoLogo',
    '-NoProfile',
    '-NonInteractive',
    '-Command',
    "Add-Type -AssemblyName System.Security; [Convert]::ToBase64String([Security.Cryptography.ProtectedData]::"
        "$method([Convert]::FromBase64String([Console]::In.ReadToEnd()),\u0024null,[Security.Cryptography.DataProtectionScope]::CurrentUser))"
  ]);
  process.stdin.write(base64Encode(input));
  await process.stdin.close();
  final output = process.stdout.transform(utf8.decoder).join();
  await process.stderr.drain<void>();
  if (await process.exitCode != 0) throw StateError('DPAPI unavailable');
  return base64Decode((await output).trim());
}
