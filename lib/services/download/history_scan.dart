/// Resolves ordinary uploads only. A non-zero CID always takes priority.
enum PartMatch { exact, byPage, otherPart, conflict, missingId, unrelated }

PartMatch matchPart({
  required int aid, required String bvid, required int cid, required int? page,
  required int? remoteAid, required String? remoteBvid,
  required int? remoteCid, required int? remotePage,
}) {
  final hasAid = remoteAid != null && remoteAid > 0;
  final hasBvid = remoteBvid != null && remoteBvid.isNotEmpty;
  final sameVideo = (hasAid && remoteAid == aid) ||
      (hasBvid && remoteBvid == bvid);
  final conflict = (hasAid && remoteAid != aid) ||
      (hasBvid && remoteBvid != bvid);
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
          ? ScanStop.end : ScanStop.invalid;
    }
    if (cursor.viewAt != 0 && next.viewAt > cursor.viewAt) {
      return ScanStop.reversed;
    }
    if (!_seen.add(next)) return ScanStop.repeat;
    cursor = next;
    return null;
  }
}
