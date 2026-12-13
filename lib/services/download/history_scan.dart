import 'package:PiliPlus/models_new/history/data.dart';
import 'package:PiliPlus/models_new/history/list.dart';
import 'package:PiliPlus/services/download/watch_progress.dart';
import 'package:collection/collection.dart';

/// Resolves ordinary uploads only. A non-zero CID always takes priority.
enum PartMatch { exact, byPage, otherPart, conflict, missingId, unrelated }

PartMatch matchPart({
  required int aid,
  required String bvid,
  required int cid,
  required int? page,
  required int? remoteAid,
  required String? remoteBvid,
  required int? remoteCid,
  required int? remotePage,
}) {
  final hasAid = remoteAid != null && remoteAid > 0;
  final hasBvid = remoteBvid != null && remoteBvid.isNotEmpty;
  final sameVideo =
      (hasAid && remoteAid == aid) || (hasBvid && remoteBvid == bvid);
  final conflict =
      (hasAid && remoteAid != aid) || (hasBvid && remoteBvid != bvid);
  if (remoteCid != null && remoteCid > 0 && remoteCid == cid) {
    return conflict ? PartMatch.conflict : PartMatch.exact;
  }
  if (!sameVideo) return PartMatch.unrelated;
  if (conflict) return PartMatch.conflict;
  if (remoteCid != null && remoteCid > 0) return PartMatch.otherPart;
  if (remoteCid != null && remoteCid < 0) return PartMatch.missingId;
  if (page == null || page <= 0 || remotePage == null || remotePage <= 0) {
    return PartMatch.missingId;
  }
  return page == remotePage ? PartMatch.byPage : PartMatch.otherPart;
}

enum ScanStop {
  complete('已匹配所有缓存'),
  end('已到历史末尾'),
  limit('达到本轮查询上限'),
  invalid('下一页游标不完整'),
  repeat('接口返回重复游标'),
  reversed('下一页时间异常'),
  missing('接口未返回历史列表');

  const ScanStop(this.label);
  final String label;
}

typedef ScanCursor = ({int max, int viewAt, String? business});

class HistoryScan {
  ScanCursor cursor = (max: 0, viewAt: 0, business: null);
  final _seen = <ScanCursor>{};
  int pages = 0;
  int rows = 0;

  ScanStop? advance(ScanCursor next, {required bool fromServer}) {
    if (next.max <= 0 || next.viewAt <= 0) {
      return fromServer && next.max == 0 && next.viewAt == 0
          ? ScanStop.end
          : ScanStop.invalid;
    }
    if (cursor.viewAt != 0 && next.viewAt > cursor.viewAt) {
      return ScanStop.reversed;
    }
    if (!_seen.add(next)) return ScanStop.repeat;
    cursor = next;
    return null;
  }
}

/// Normalized target descriptor used by the history matching engine so both
/// [DownloadService] and unit tests run the exact same matching pipeline.
typedef HistoryMatchTarget<T> = ({
  T entry,
  int aid,
  String bvid,
  int cid,
  int? page,
  int totalTimeMilli,
  String? episodeBusiness,
  int? episodeId,
});

typedef HistoryBatchMatchResult<T> = ({
  Map<T, int?> matches,
  Map<T, String> reasons,
  Set<T> matchedByPage,
});

typedef HistoryScanSyncResult<T> = ({
  Map<T, int?> matches,
  Map<T, String> reasons,
  Set<T> matchedByPage,
  int pages,
  int rows,
  ScanStop stop,
});

/// Matches a list of history items against [targets].
///
/// Ordinary uploads (`archive`) are validated solely by [matchPart], while
/// `pgc` and `cheese` episodes match on `(business, epid)` and verify CID when
/// present.
HistoryBatchMatchResult<T> matchHistoryItems<T>({
  required List<HistoryMatchTarget<T>> targets,
  required Iterable<HistoryItemModel> items,
  Map<T, int?>? existingMatches,
  Map<T, String>? existingReasons,
  Set<T>? existingByPage,
}) {
  final matches = existingMatches ?? Map<T, int?>.identity();
  final reasons = existingReasons ?? Map<T, String>.identity();
  final byPage = existingByPage ?? Set<T>.identity();

  final videos = targets.where((t) => t.episodeBusiness == null).toList();
  final byAid = groupBy(videos, (t) => t.aid);
  final byBvid = groupBy(videos, (t) => t.bvid);
  final byCid = groupBy(videos, (t) => t.cid);

  final episodes = <(String, int), HistoryMatchTarget<T>>{
    for (final t in targets)
      if (t.episodeBusiness case final biz?)
        if (t.episodeId case final epId?) (biz, epId): t,
  };

  for (final item in items) {
    final id = item.history;
    HistoryMatchTarget<T>? matchedTarget;
    var fallback = false;

    if (id.business == 'archive') {
      final candidates = <HistoryMatchTarget<T>>[];
      final candidateFallback = <bool>[];
      final relevant = <HistoryMatchTarget<T>>{
        ...?byAid[id.oid],
        ...?byCid[id.cid],
        if (id.bvid?.isNotEmpty == true) ...?byBvid[id.bvid],
      };

      for (final target in relevant) {
        final kind = matchPart(
          aid: target.aid,
          bvid: target.bvid,
          cid: target.cid,
          page: target.page,
          remoteAid: id.oid,
          remoteBvid: id.bvid,
          remoteCid: id.cid,
          remotePage: id.page,
        );
        switch (kind) {
          case PartMatch.exact:
            candidates.add(target);
            candidateFallback.add(false);
          case PartMatch.byPage:
            candidates.add(target);
            candidateFallback.add(true);
          case PartMatch.otherPart:
            reasons[target.entry] ??=
                '同一投稿返回了其他分 P（CID ${id.cid ?? "未知"}）';
          case PartMatch.conflict:
            reasons[target.entry] = '云端与缓存的投稿编号冲突';
          case PartMatch.missingId:
            reasons[target.entry] ??= '云端缺少可用的 CID 或分 P 序号';
          case PartMatch.unrelated:
            break;
        }
      }

      if (candidates.length != 1) {
        for (final target in candidates) {
          reasons[target.entry] = '同一分 P 对应多个缓存，跳过';
        }
        continue;
      }
      matchedTarget = candidates.single;
      fallback = candidateFallback.single;
    } else if (id.business == 'pgc' || id.business == 'cheese') {
      final epId = id.epid;
      if (epId != null) {
        final target = episodes[(id.business!, epId)];
        if (target != null) {
          if (id.cid case final remoteCid?
              when remoteCid > 0 && remoteCid != target.cid) {
            reasons[target.entry] = '云端与缓存的剧集 CID 冲突';
            continue;
          }
          matchedTarget = target;
        }
      }
    }

    if (matchedTarget == null || matches.containsKey(matchedTarget.entry)) {
      continue;
    }
    final seconds = item.progress;
    if (seconds == null || seconds < -1) {
      reasons[matchedTarget.entry] = '云端进度缺失或无效';
      continue;
    }
    if (fallback) {
      byPage.add(matchedTarget.entry);
    }
    matches[matchedTarget.entry] = seconds == -1
        ? DownloadWatchProgress.completed
        : DownloadWatchProgress.position(
            seconds * Duration.millisecondsPerSecond,
            matchedTarget.totalTimeMilli,
          );
  }

  return (
    matches: matches,
    reasons: reasons,
    matchedByPage: byPage,
  );
}

/// Runs the cursor-paginated history scan up to [maxPages] using [fetchPage].
Future<HistoryScanSyncResult<T>> scanWatchHistoryPages<T>({
  required List<HistoryMatchTarget<T>> targets,
  required Future<HistoryData> Function(ScanCursor cursor) fetchPage,
  int maxPages = 40,
}) async {
  final matches = Map<T, int?>.identity();
  final reasons = Map<T, String>.identity();
  final byPage = Set<T>.identity();
  final scan = HistoryScan();
  var stop = ScanStop.limit;

  for (var i = 0; i < maxPages; i++) {
    if (matches.length == targets.length) {
      stop = ScanStop.complete;
      break;
    }
    final data = await fetchPage(scan.cursor);
    scan.pages++;
    final history = data.list;
    if (history == null || history.isEmpty) {
      stop = history == null ? ScanStop.missing : ScanStop.end;
      break;
    }
    scan.rows += history.length;

    matchHistoryItems<T>(
      targets: targets,
      items: history,
      existingMatches: matches,
      existingReasons: reasons,
      existingByPage: byPage,
    );

    if (matches.length == targets.length) {
      stop = ScanStop.complete;
      break;
    }
    final last = history.last;
    final next =
        data.cursor ??
        (
          max: last.history.oid ?? 0,
          viewAt: last.viewAt ?? 0,
          business: last.history.business,
        );
    final reason = scan.advance(next, fromServer: data.cursor != null);
    if (reason != null) {
      stop = reason;
      break;
    }
  }

  return (
    matches: matches,
    reasons: reasons,
    matchedByPage: byPage,
    pages: scan.pages,
    rows: scan.rows,
    stop: stop,
  );
}

/// Formats a user-facing label for Bilibili `/x/web-interface/wbi/view` status
/// codes returned during on-demand unmatched diagnosis.
String describeArchiveStatus(int? code, [String? message]) => switch (code) {
  0 => '稿件可公开访问（可能超出 40 页范围，或被同投稿其他分 P 覆盖）',
  62012 => '当前账号无法访问（62012：稿件仅 UP 主可见/私密，云端历史不返回）',
  -404 => '稿件详情不可用（-404：稿件已下架或删除）',
  62002 => '稿件不可见（62002：审核中或已锁定）',
  62004 => '稿件审核中（62004）',
  null => '状态检查失败${message != null && message.isNotEmpty ? "（$message）" : ""}',
  _ =>
    '稿件状态异常（代码 $code${message != null && message.isNotEmpty ? "：$message" : ""}）',
};
