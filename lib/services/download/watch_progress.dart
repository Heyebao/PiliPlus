import 'dart:math' show max, min;

import 'package:hive_ce/hive.dart';

final class DownloadWatchProgress {
  const DownloadWatchProgress(this._box);

  final Box<int> _box;
  static const completed = -1;

  static String key(int cid, int? mid) => 'account/$cid/${mid ?? 0}';

  int? read(int cid, int duration, {required int? mid}) {
    final local = _box.get(cid.toString());
    // Older versions store completion as the duration in the unscoped key.
    final legacy =
        local != null && local > 0 && duration > 0 && local >= duration - 400
        ? completed
        : local;
    return farther(legacy, _box.get(key(cid, mid)));
  }

  static int? farther(int? a, int? b) {
    if (a == completed || b == completed) return completed;
    final position = max(a ?? 0, b ?? 0);
    return position > 0 ? position : null;
  }

  static int? position(int milliseconds, int duration) {
    if (milliseconds <= 0) return null;
    // A position at the end is distinct from the player's completion event.
    return duration > 1 ? min(milliseconds, duration - 1) : milliseconds;
  }

  static bool reachedEnd(int milliseconds, int duration) =>
      milliseconds > 0 &&
      duration > 0 &&
      milliseconds >= duration - min(1000, duration ~/ 10);

  Future<void> delete(Iterable<int> cids) {
    final keys = cids.map((cid) => cid.toString()).toSet();
    if (keys.isEmpty) return Future.value();
    return _box.deleteAll([
      for (final key in _box.keys.whereType<String>())
        if (keys.contains(key) ||
            (key.startsWith('account/') && keys.contains(key.split('/')[1])))
          key,
    ]);
  }
}
