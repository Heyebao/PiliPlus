import 'dart:convert';

import 'package:PiliPlus/services/download/watch_progress.dart';
import 'package:hive_ce/hive.dart';

typedef WatchProgressMergeResult = ({
  Map<String, int> updates,
  int totalIncoming,
  int added,
  int advanced,
  int retained,
  int unchanged,
});

/// Versioned serialization, validation, and non-destructive merge for
/// [DownloadWatchProgress] stored in Hive.
abstract final class WatchProgressBackup {
  static const String backupType = 'piliplus_watch_progress';
  static const int currentFormatVersion = 1;
  static const String remoteFileName = 'piliplus_watch_progress.json';
  static const String remoteTempFileName = 'piliplus_watch_progress.json.tmp';

  static final _accountKeyRegExp = RegExp(r'^account/([1-9]\d*)/(0|[1-9]\d*)$');
  static final _legacyKeyRegExp = RegExp(r'^[1-9]\d*$');
  static const _encoder = JsonEncoder.withIndent('  ');

  static bool isValidKey(String key) =>
      _accountKeyRegExp.hasMatch(key) || _legacyKeyRegExp.hasMatch(key);

  static bool isValidValue(int value) =>
      value == DownloadWatchProgress.completed || value > 0;

  /// Extracts all valid watch progress entries from [box] in deterministic key
  /// order.
  static Map<String, int> snapshotBox(Box<int> box) {
    final result = <String, int>{};
    final keys = <String>[];
    for (final rawKey in box.keys) {
      if (rawKey is String && isValidKey(rawKey)) {
        keys.add(rawKey);
      }
    }
    keys.sort();
    for (final key in keys) {
      final value = box.get(key);
      if (value != null && isValidValue(value)) {
        result[key] = value;
      }
    }
    return result;
  }

  /// Builds the structured backup payload map.
  static Map<String, Object?> buildPayload(
    Map<String, int> entries, {
    DateTime? exportedAt,
  }) {
    final sorted = <String, int>{};
    final keys = entries.keys.where(isValidKey).toList()..sort();
    for (final key in keys) {
      final value = entries[key]!;
      if (isValidValue(value)) {
        sorted[key] = value;
      }
    }
    return <String, Object?>{
      'type': backupType,
      'formatVersion': currentFormatVersion,
      'exportedAt': (exportedAt ?? DateTime.now()).toUtc().toIso8601String(),
      'entries': sorted,
    };
  }

  /// Encodes [entries] into formatted JSON text.
  static String encode(
    Map<String, int> entries, {
    DateTime? exportedAt,
  }) => _encoder.convert(buildPayload(entries, exportedAt: exportedAt));

  /// Encodes all valid entries in [box] into formatted JSON text.
  static String encodeBox(Box<int> box, {DateTime? exportedAt}) =>
      encode(snapshotBox(box), exportedAt: exportedAt);

  /// Validates the entire decoded JSON object before returning parsed entries.
  /// Throws [FormatException] if the payload is malformed or uses a newer
  /// unsupported schema version.
  static Map<String, int> parseJsonObject(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('观看进度备份根节点必须为 JSON 对象');
    }
    if (raw['type'] != backupType) {
      throw const FormatException('不是有效的观看进度备份文件（缺少正确的 type 字段）');
    }
    final version = raw['formatVersion'];
    if (version is! int || version < 1) {
      throw const FormatException('备份文件缺少合法的 formatVersion');
    }
    if (version > currentFormatVersion) {
      throw FormatException(
        '备份格式版本过高（v$version，当前支持 v$currentFormatVersion），请升级应用后再导入',
      );
    }
    final rawEntries = raw['entries'];
    if (rawEntries is! Map) {
      throw const FormatException('备份文件缺少有效的 entries 映射');
    }

    final parsed = <String, int>{};
    for (final entry in rawEntries.entries) {
      final key = entry.key;
      final value = entry.value;
      if (key is! String || !isValidKey(key)) {
        throw FormatException('包含非法进度键：$key');
      }
      if (value is! int || !isValidValue(value)) {
        throw FormatException('键 $key 包含非法进度值：$value');
      }
      parsed[key] = value;
    }
    return parsed;
  }

  /// Decodes and validates a JSON string into a verified progress map.
  static Map<String, int> decode(String jsonText) {
    final Object? decoded;
    try {
      decoded = jsonDecode(jsonText);
    } on FormatException catch (e) {
      throw FormatException('JSON 解析失败：${e.message}');
    }
    return parseJsonObject(decoded);
  }

  /// Non-destructively merges [incoming] into [current] using
  /// [DownloadWatchProgress.farther]. Existing keys not present in [incoming]
  /// are always preserved.
  static WatchProgressMergeResult mergeMaps(
    Map<String, int> current,
    Map<String, int> incoming,
  ) {
    final updates = <String, int>{};
    var added = 0;
    var advanced = 0;
    var retained = 0;
    var unchanged = 0;

    for (final entry in incoming.entries) {
      final key = entry.key;
      final value = entry.value;
      if (!isValidKey(key) || !isValidValue(value)) continue;
      final existing = current[key];
      if (existing == null) {
        updates[key] = value;
        added++;
        continue;
      }
      final merged = DownloadWatchProgress.farther(existing, value);
      if (merged != null && merged != existing) {
        updates[key] = merged;
        advanced++;
      } else if (existing != value) {
        retained++;
      } else {
        unchanged++;
      }
    }

    return (
      updates: updates,
      totalIncoming: incoming.length,
      added: added,
      advanced: advanced,
      retained: retained,
      unchanged: unchanged,
    );
  }

  /// Combines [base] and [other] into a single merged snapshot map without
  /// mutating either input.
  static Map<String, int> combineSnapshots(
    Map<String, int> base,
    Map<String, int> other,
  ) {
    final merged = Map<String, int>.of(base);
    final diff = mergeMaps(merged, other);
    merged.addAll(diff.updates);
    return merged;
  }

  /// Validates and merges [incoming] into [box]. Never clears existing keys.
  static Future<WatchProgressMergeResult> mergeIntoBox(
    Box<int> box,
    Map<String, int> incoming,
  ) async {
    final current = snapshotBox(box);
    final result = mergeMaps(current, incoming);
    if (result.updates.isNotEmpty) {
      await box.putAll(result.updates);
    }
    return result;
  }

  /// Human-readable summary of a merge result.
  static String formatMergeSummary(WatchProgressMergeResult result) =>
      '共读取 ${result.totalIncoming} 条：'
      '新增 ${result.added} 条，推进 ${result.advanced} 条，'
      '保留本地较新 ${result.retained} 条，无变化 ${result.unchanged} 条';
}
