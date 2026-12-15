import 'dart:convert';
import 'dart:math' show max;

import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:hive_ce/hive.dart';

enum HeartBeatSendResult {
  success,
  retryableError,
  dropError,
}

final class PendingHeartBeat {
  const PendingHeartBeat({
    required this.mid,
    required this.cid,
    required this.progress,
    required this.videoType,
    required this.updatedAt,
    this.aid,
    this.bvid,
    this.epid,
    this.seasonId,
    this.subType,
  });

  final int mid;
  final int cid;
  final int progress;
  final VideoType videoType;
  final int updatedAt;
  final int? aid;
  final String? bvid;
  final int? epid;
  final int? seasonId;
  final int? subType;

  String get key => '$mid:$cid';

  PendingHeartBeat copyWith({
    int? progress,
    VideoType? videoType,
    int? updatedAt,
    int? aid,
    String? bvid,
    int? epid,
    int? seasonId,
    int? subType,
  }) => PendingHeartBeat(
    mid: mid,
    cid: cid,
    progress: progress ?? this.progress,
    videoType: videoType ?? this.videoType,
    updatedAt: updatedAt ?? this.updatedAt,
    aid: aid ?? this.aid,
    bvid: bvid ?? this.bvid,
    epid: epid ?? this.epid,
    seasonId: seasonId ?? this.seasonId,
    subType: subType ?? this.subType,
  );

  Map<String, dynamic> toJson() => {
    'mid': mid,
    'cid': cid,
    'progress': progress,
    'videoType': videoType.name,
    'updatedAt': updatedAt,
    'aid': ?aid,
    'bvid': ?bvid,
    'epid': ?epid,
    'seasonId': ?seasonId,
    'subType': ?subType,
  };

  static PendingHeartBeat? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final mid = asInt(raw['mid']);
    final cid = asInt(raw['cid']);
    final progress = asInt(raw['progress']);
    final updatedAt = asInt(raw['updatedAt']);
    if (mid == null ||
        mid <= 0 ||
        cid == null ||
        cid <= 0 ||
        progress == null ||
        progress == 0 ||
        progress < -1 ||
        updatedAt == null) {
      return null;
    }
    final typeName = raw['videoType'];
    final videoType = switch (typeName) {
      'pgc' => VideoType.pgc,
      'pugv' => VideoType.pugv,
      _ => VideoType.ugc,
    };
    final bvid = raw['bvid'];
    return PendingHeartBeat(
      mid: mid,
      cid: cid,
      progress: progress,
      videoType: videoType,
      updatedAt: updatedAt,
      aid: asInt(raw['aid']),
      bvid: bvid is String && bvid.isNotEmpty ? bvid : null,
      epid: asInt(raw['epid']),
      seasonId: asInt(raw['seasonId']),
      subType: asInt(raw['subType']),
    );
  }

  static int? asInt(Object? value) => switch (value) {
    final int v => v,
    final String s => int.tryParse(s),
    _ => null,
  };
}

final class PendingHeartBeatStore {
  PendingHeartBeatStore(
    this._box, {
    this.storageKey = LocalCacheKey.pendingHeartBeats,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  static const maxEntries = 100;
  static const maxAge = Duration(days: 30);

  final Box<dynamic> _box;
  final String storageKey;
  final DateTime Function() _now;

  Map<String, PendingHeartBeat>? _cache;
  final Map<String, int> _versions = {};
  int _nextVersion = 0;
  bool _flushing = false;

  static int fartherProgress(int a, int b) {
    if (a == -1 || b == -1) return -1;
    return max(a, b);
  }

  static HeartBeatSendResult classifyStatus(int? statusCode, Object? data) {
    if (statusCode == 200 && data is Map) {
      final code = data['code'];
      if (code == 0) {
        return HeartBeatSendResult.success;
      }
      if (code is int) {
        // Retry on auth/risk/rate-limit codes; drop permanent business errors.
        if (code == -101 || code == -412 || code == -509) {
          return HeartBeatSendResult.retryableError;
        }
        return HeartBeatSendResult.dropError;
      }
    }
    return HeartBeatSendResult.retryableError;
  }

  Map<String, PendingHeartBeat> _ensureLoaded() {
    final cached = _cache;
    if (cached != null) return cached;
    final loaded = <String, PendingHeartBeat>{};
    final raw = _box.get(storageKey);
    if (raw is String && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final entry in decoded) {
            final item = PendingHeartBeat.fromJson(entry);
            if (item != null) {
              loaded[item.key] = item;
            }
          }
        }
      } catch (_) {}
    }
    _cache = loaded;
    return loaded;
  }

  bool containsKey(String key) => _ensureLoaded().containsKey(key);

  bool hasPendingFor(int mid) =>
      _ensureLoaded().values.any((item) => item.mid == mid);

  List<PendingHeartBeat> pendingFor(int mid) {
    final items = _ensureLoaded().values
        .where((item) => item.mid == mid)
        .toList()
      ..sort((a, b) => a.updatedAt.compareTo(b.updatedAt));
    return items;
  }

  Future<int> record(PendingHeartBeat item) async {
    final map = _ensureLoaded();
    final existing = map[item.key];
    final merged = existing == null
        ? item
        : item.copyWith(
            progress: fartherProgress(existing.progress, item.progress),
            updatedAt: max(existing.updatedAt, item.updatedAt),
            aid: item.aid ?? existing.aid,
            bvid: item.bvid ?? existing.bvid,
            epid: item.epid ?? existing.epid,
            seasonId: item.seasonId ?? existing.seasonId,
            subType: item.subType ?? existing.subType,
          );
    map[item.key] = merged;
    final version = ++_nextVersion;
    _versions[item.key] = version;
    _prune(map);
    await _persist(map);
    return version;
  }

  Future<void> markSent(
    String key,
    int sentProgress, {
    int? version,
  }) async {
    final map = _ensureLoaded();
    final existing = map[key];
    if (existing == null) return;
    if (version != null && (_versions[key] ?? 0) > version) return;
    if (fartherProgress(existing.progress, sentProgress) != sentProgress) {
      return;
    }
    map.remove(key);
    _versions.remove(key);
    await _persist(map);
  }

  Future<void> removeIfVersion(String key, int version) async {
    final map = _ensureLoaded();
    if (!map.containsKey(key)) return;
    if ((_versions[key] ?? 0) != version) return;
    map.remove(key);
    _versions.remove(key);
    await _persist(map);
  }

  Future<int> flush(
    int mid,
    Future<HeartBeatSendResult> Function(PendingHeartBeat item) send, {
    bool Function()? shouldContinue,
  }) async {
    if (_flushing) return 0;
    final map = _ensureLoaded();
    final pruned = _prune(map);
    if (pruned) {
      await _persist(map);
    }
    final snapshot = pendingFor(mid);
    if (snapshot.isEmpty) return 0;

    _flushing = true;
    var uploaded = 0;
    try {
      for (final item in snapshot) {
        if (shouldContinue != null && !shouldContinue()) break;
        final versionBeforeSend = _versions[item.key] ?? 0;
        final HeartBeatSendResult result;
        try {
          result = await send(item);
        } catch (_) {
          break;
        }
        switch (result) {
          case HeartBeatSendResult.success:
            await markSent(
              item.key,
              item.progress,
              version: versionBeforeSend,
            );
            uploaded++;
          case HeartBeatSendResult.dropError:
            await removeIfVersion(item.key, versionBeforeSend);
          case HeartBeatSendResult.retryableError:
            return uploaded;
        }
      }
      return uploaded;
    } finally {
      _flushing = false;
    }
  }

  bool _prune(Map<String, PendingHeartBeat> map) {
    var changed = false;
    final cutoff = _now().subtract(maxAge).millisecondsSinceEpoch;
    final expiredKeys = [
      for (final entry in map.entries)
        if (entry.value.updatedAt < cutoff) entry.key,
    ];
    for (final key in expiredKeys) {
      map.remove(key);
      _versions.remove(key);
      changed = true;
    }
    if (map.length > maxEntries) {
      final sorted = map.values.toList()
        ..sort((a, b) => a.updatedAt.compareTo(b.updatedAt));
      final removeCount = map.length - maxEntries;
      for (var i = 0; i < removeCount; i++) {
        final key = sorted[i].key;
        map.remove(key);
        _versions.remove(key);
      }
      changed = true;
    }
    return changed;
  }

  Future<void> _persist(Map<String, PendingHeartBeat> map) async {
    if (map.isEmpty) {
      await _box.delete(storageKey);
    } else {
      await _box.put(
        storageKey,
        jsonEncode([for (final item in map.values) item.toJson()]),
      );
    }
  }
}
