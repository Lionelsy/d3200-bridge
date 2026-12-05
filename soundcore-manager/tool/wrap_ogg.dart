import 'dart:io';

import 'package:anker_recorder/audio/ogg_opus.dart';

Future<void> main(List<String> args) async {
  if (args.length != 1) {
    stderr.writeln('usage: dart run tool/wrap_ogg.dart <raw.opus>');
    exit(2);
  }
  stdout.writeln(await OggOpus.ensurePlayable(args.single));
}
