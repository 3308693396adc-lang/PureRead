import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

const _uiForbidden = 0x1;

Uint8List protectData(Uint8List plain) => _convert(plain, protect: true);

Uint8List unprotectData(Uint8List blob) => _convert(blob, protect: false);

Uint8List _convert(Uint8List input, {required bool protect}) {
  if (input.isEmpty) return Uint8List(0);
  final bytes = calloc<Uint8>(input.length);
  bytes.asTypedList(input.length).setAll(0, input);
  final incoming = calloc<CRYPT_INTEGER_BLOB>();
  final outgoing = calloc<CRYPT_INTEGER_BLOB>();
  incoming.ref
    ..cbData = input.length
    ..pbData = bytes;
  try {
    final noText = Pointer<Utf16>.fromAddress(0);
    final noTextOut = Pointer<Pointer<Utf16>>.fromAddress(0);
    final noBlob = Pointer<CRYPT_INTEGER_BLOB>.fromAddress(0);
    final noPrompt = Pointer<CRYPTPROTECT_PROMPTSTRUCT>.fromAddress(0);
    final reserved = Pointer<Void>.fromAddress(0);
    final result = protect
        ? CryptProtectData(
            incoming,
            noText,
            noBlob,
            reserved,
            noPrompt,
            _uiForbidden,
            outgoing,
          )
        : CryptUnprotectData(
            incoming,
            noTextOut,
            noBlob,
            reserved,
            noPrompt,
            _uiForbidden,
            outgoing,
          );
    if (result == 0) {
      throw StateError(
        protect
            ? 'Unable to protect API key'
            : 'Unable to read protected API key',
      );
    }
    final copy = Uint8List.fromList(
      outgoing.ref.pbData.asTypedList(outgoing.ref.cbData),
    );
    LocalFree(outgoing.ref.pbData);
    return copy;
  } finally {
    calloc.free(bytes);
    calloc.free(incoming);
    calloc.free(outgoing);
  }
}
