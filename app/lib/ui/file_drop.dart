import 'dart:async';

import 'package:super_drag_and_drop/super_drag_and_drop.dart';

Future<String?> droppedFilePath(DropItem item) async {
  final reader = item.dataReader;
  if (reader == null || !reader.canProvide(Formats.fileUri)) return null;
  final result = Completer<Uri?>();
  void finish(Uri? uri) {
    if (!result.isCompleted) result.complete(uri);
  }

  reader.getValue(Formats.fileUri, finish, onError: (_) => finish(null));
  final uri = await result.future.timeout(
    const Duration(seconds: 3),
    onTimeout: () => null,
  );
  return uri != null && uri.scheme == 'file' ? uri.toFilePath() : null;
}
