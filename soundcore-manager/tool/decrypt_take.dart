import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/crypto/device_crypto.dart';

Uint8List hex(String s) => Uint8List.fromList([
      for (var i = 0; i < s.length; i += 2)
        int.parse(s.substring(i, i + 2), radix: 16),
    ]);

Future<void> main(List<String> args) async {
  if (args.length != 4) {
    stderr.writeln('usage: decrypt_take <raw.opus> <keys.json> <fileId> <out.opus>');
    exit(2);
  }
  final all = jsonDecode(File(args[1]).readAsStringSync()) as Map<String, dynamic>;
  final entry = all[args[2]] as Map<String, dynamic>;
  final dec = AesCtrStreamDecrypt(
    fileKey: hex(entry['key'] as String),
    nonce: hex(entry['nonce'] as String),
  );
  final raw = File(args[0]).readAsBytesSync();
  final out = BytesBuilder(copy: false);
  var index = 0;
  for (var o = 0; o + 160 <= raw.length; o += 160) {
    final plain = dec.decryptChunk(Uint8List.sublistView(raw, o, o + 160), index++);
    if (plain != null) out.add(plain);
  }
  File(args[3]).writeAsBytesSync(out.toBytes(), flush: true);
  stdout.writeln('${args[3]} chunks=$index bytes=${out.length}');
}
