import 'dart:async';
import 'dart:convert' show jsonDecode, jsonEncode;
import 'dart:io' show Directory, File;
import 'dart:math' show max;

import 'package:PiliPlus/grpc/dm.dart';
import 'package:PiliPlus/http/download.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/sponsor_block.dart';
import 'package:PiliPlus/http/user.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models_new/download/bili_download_entry_info.dart';
import 'package:PiliPlus/models_new/download/bili_download_media_file_info.dart';
import 'package:PiliPlus/services/download/history_scan.dart';
import 'package:PiliPlus/models_new/pgc/pgc_info_model/episode.dart' as pgc;
import 'package:PiliPlus/models_new/pgc/pgc_info_model/result.dart';
import 'package:PiliPlus/models_new/video/video_detail/data.dart';
import 'package:PiliPlus/models_new/video/video_detail/episode.dart' as ugc;
import 'package:PiliPlus/models_new/video/video_detail/page.dart';
import 'package:PiliPlus/models_new/video/video_play_info/subtitle.dart';
import 'package:PiliPlus/services/download/download_manager.dart';
import 'package:PiliPlus/services/download/pending_heartbeat.dart';
import 'package:PiliPlus/services/download/watch_progress.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/cache_manager.dart';
import 'package:PiliPlus/utils/danmaku_utils.dart';
import 'package:PiliPlus/utils/extension/file_ext.dart';
import 'package:PiliPlus/utils/extension/string_ext.dart';
import 'package:PiliPlus/utils/id_utils.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/subtitle_utils.dart';
import 'package:collection/collection.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart'
    show kDebugMode, debugPrint, Listenable, ValueNotifier, VoidCallback;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as path;
import 'package:synchronized/synchronized.dart';

// ref https://github.com/10miaomiao/bilimiao2/blob/master/bilimiao-download/src/main/java/cn/a10miaomiao/bilimiao/download/DownloadService.kt

typedef UnmatchedWatchEntry = ({
  BiliDownloadEntryInfo entry,
  String title,
  String reason,
  String? reportHint,
});

typedef WatchProgressSyncResult = ({
  int total,
  int updated,
  int completed,
  int retained,
  int unmatched,
  int uploaded,
  String summary,
  List<String> details,
  List<UnmatchedWatchEntry> unmatchedEntries,
});

typedef WatchProgressSearchRecoveryResult = ({
  int searched,
  int matched,
  int updated,
  int completed,
  int retained,
  Set<BiliDownloadEntryInfo> recoveredEntries,
});

class DownloadService extends GetxService {
  static const _entryFile = 'entry.json';
  static const _indexFile = 'index.json';
  static const _maxDanmakuConcurrency = 4;

  final _downloadLock = Lock();

  final flagNotifier = SetNotifier();
  final waitDownloadQueue = RxList<BiliDownloadEntryInfo>();
  final downloadList = <BiliDownloadEntryInfo>[];

  int? _curCid;
  int? get curCid => _curCid;
  final curDownload = Rxn<BiliDownloadEntryInfo>();
  void _updateCurStatus(DownloadStatus status) {
    if (curDownload.value != null) {
      curDownload
        ..value!.status = status
        ..refresh();
    }
  }

  DownloadManager? _downloadManager;
  DownloadManager? _audioDownloadManager;

  static const _autoSyncCooldown = Duration(seconds: 60);

  late Future<void> waitForInitialization;
  late final _watchProgress = DownloadWatchProgress(GStorage.watchProgress);
  final _watchProgressRevision = ValueNotifier(0);
  late final List<StreamSubscription> _watchProgressSubscriptions;
  DateTime? _lastWatchProgressSyncAt;
  int? _lastWatchProgressSyncMid;
  Future<WatchProgressSyncResult>? _watchProgressSyncTask;
  int? _watchProgressSyncMid;

  Listenable get watchProgressChanges => _watchProgressRevision;

  int? watchProgressFor(BiliDownloadEntryInfo entry) {
    final account = Accounts.history;
    return _watchProgress.read(
      entry.cid,
      entry.totalTimeMilli,
      mid: account is LoginAccount ? account.mid : null,
    );
  }

  Future<BiliDownloadEntryInfo?> findWatchProgressEntry(
    int cid,
    int aid, {
    int? epid,
  }) async {
    await waitForInitialization;
    return downloadList.firstWhereOrNull(
      (e) =>
          e.cid == cid &&
          e.avid == aid &&
          (epid == null || e.ep == null || e.ep!.episodeId == epid),
    );
  }

  Future<void> saveWatchProgress(
    BiliDownloadEntryInfo entry,
    Account account, {
    required Duration position,
    required int reportedDuration,
    required bool completed,
  }) async {
    if (!identical(account, Accounts.history) ||
        !downloadList.any((item) => identical(item, entry))) {
      return;
    }
    final mid = account is LoginAccount ? account.mid : null;
    final previous = _watchProgress.read(
      entry.cid,
      entry.totalTimeMilli,
      mid: mid,
    );
    final duration = max(entry.totalTimeMilli, reportedDuration);
    final milliseconds = position.inMilliseconds;
    final candidate =
        completed && DownloadWatchProgress.reachedEnd(milliseconds, duration)
        ? DownloadWatchProgress.completed
        : DownloadWatchProgress.position(milliseconds, duration);
    final next = DownloadWatchProgress.farther(previous, candidate);
    if (next == null || next == previous) return;
    await GStorage.watchProgress.put(
      DownloadWatchProgress.key(entry.cid, mid),
      next,
    );
  }

  static HistoryMatchTarget<BiliDownloadEntryInfo> _toHistoryTarget(
    BiliDownloadEntryInfo entry,
  ) {
    final ep = entry.ep;
    return (
      entry: entry,
      aid: entry.avid,
      bvid: entry.bvid,
      cid: entry.cid,
      page: entry.pageData?.page,
      totalTimeMilli: entry.totalTimeMilli,
      episodeBusiness: ep == null
          ? null
          : (ep.from == VideoType.pugv.name ? 'cheese' : 'pgc'),
      episodeId: ep?.episodeId,
    );
  }

  static String _formatUnmatchedDetail(UnmatchedWatchEntry item) =>
      '${item.title}\nCID ${item.entry.cid} · ${item.reason}'
      '${item.reportHint == null ? "" : "\n${item.reportHint}"}';

  static String? _reportHintForEntry(int cid) {
    final heartbeatAccount = Accounts.heartbeat;
    if (!heartbeatAccount.isLogin) {
      return '当前处于无痕模式，离线播放未向云端上报进度';
    }
    if (Pref.historyPause) {
      return '已暂停观看历史，离线播放未向云端上报进度';
    }
    return VideoHttp.reportFailure(heartbeatAccount, cid);
  }

  Future<void> autoSyncWatchProgress() async {
    final account = Accounts.history;
    if (account is! LoginAccount) return;
    if (_watchProgressSyncTask != null) return;

    final now = DateTime.now();
    final inCooldown =
        _lastWatchProgressSyncMid == account.mid &&
        _lastWatchProgressSyncAt != null &&
        now.difference(_lastWatchProgressSyncAt!) < _autoSyncCooldown;
    if (inCooldown) {
      unawaited(PendingHeartBeatQueue.flush());
      return;
    }

    await waitForInitialization;
    if (downloadList.isEmpty) {
      unawaited(PendingHeartBeatQueue.flush());
      return;
    }

    try {
      final results = await Connectivity().checkConnectivity();
      if (PendingHeartBeatQueue.isOfflineResult(results)) return;
    } catch (_) {}

    if (!identical(account, Accounts.history)) return;
    try {
      await syncWatchProgress(account, silent: true);
    } catch (e) {
      if (kDebugMode) debugPrint('自动同步观看进度失败: $e');
    }
  }

  Future<WatchProgressSyncResult> syncWatchProgress(
    LoginAccount account, {
    bool silent = false,
  }) {
    final inFlight = _watchProgressSyncTask;
    if (inFlight != null && _watchProgressSyncMid == account.mid) {
      return inFlight;
    }
    final task = _syncWatchProgressInternal(account, silent: silent);
    _watchProgressSyncTask = task;
    _watchProgressSyncMid = account.mid;
    task.whenComplete(() {
      if (identical(_watchProgressSyncTask, task)) {
        _watchProgressSyncTask = null;
        _watchProgressSyncMid = null;
      }
    });
    return task;
  }

  Future<WatchProgressSyncResult> _syncWatchProgressInternal(
    LoginAccount account, {
    required bool silent,
  }) async {
    final uploaded = await PendingHeartBeatQueue.flush();
    await waitForInitialization;
    final entries = downloadList.toList();
    if (entries.isEmpty) {
      _lastWatchProgressSyncAt = DateTime.now();
      _lastWatchProgressSyncMid = account.mid;
      return (
        total: 0,
        updated: 0,
        completed: 0,
        retained: 0,
        unmatched: 0,
        uploaded: uploaded,
        summary: '',
        details: const <String>[],
        unmatchedEntries: const <UnmatchedWatchEntry>[],
      );
    }
    final targets = entries.map(_toHistoryTarget).toList();
    const pageSize = 30;

    final scanResult = await scanWatchHistoryPages<BiliDownloadEntryInfo>(
      targets: targets,
      fetchPage: (cursor) async {
        _checkWatchProgressAccount(account);
        final page = await UserHttp.historyList(
          type: 'all',
          max: cursor.max,
          viewAt: cursor.viewAt,
          business: cursor.business,
          account: account,
          ps: pageSize,
          silent: silent,
        );
        _checkWatchProgressAccount(account);
        if (!page.isSuccess) {
          final msg = page is Error ? page.errMsg : null;
          throw StateError(
            msg != null && msg.isNotEmpty
                ? '读取云端观看历史失败：$msg'
                : '读取云端观看历史失败',
          );
        }
        return page.data;
      },
    );

    _checkWatchProgressAccount(account);
    final currentEntries = Set<BiliDownloadEntryInfo>.identity()
      ..addAll(downloadList);
    final updates = <String, int>{};
    final unmatchedEntries = <UnmatchedWatchEntry>[];
    final details = <String>[];
    var total = 0, completed = 0, retained = 0, unmatched = 0;
    final mid = account.mid;
    for (final entry in entries) {
      if (!currentEntries.contains(entry)) continue;
      total++;
      if (!scanResult.matches.containsKey(entry)) {
        unmatched++;
        final part = entry.pageData?.page;
        final title = part == null ? entry.showTitle : '${entry.title} · P$part';
        final reason =
            scanResult.reasons[entry] ??
            (scanResult.stop == ScanStop.end
                ? '返回的观看历史中没有对应记录'
                : '本轮已查询的历史中没有对应记录');
        final item = (
          entry: entry,
          title: title,
          reason: reason,
          reportHint: _reportHintForEntry(entry.cid),
        );
        unmatchedEntries.add(item);
        details.add(_formatUnmatchedDetail(item));
        continue;
      }
      final cloud = scanResult.matches[entry];
      final local = _watchProgress.read(
        entry.cid,
        entry.totalTimeMilli,
        mid: mid,
      );
      final next = DownloadWatchProgress.farther(local, cloud);
      if (next != null && next != local) {
        updates[DownloadWatchProgress.key(entry.cid, mid)] = next;
        if (next == DownloadWatchProgress.completed) completed++;
      } else if (local != cloud && local != null) {
        retained++;
      }
    }
    if (updates.isNotEmpty) {
      await GStorage.watchProgress.putAll(updates);
    }
    _lastWatchProgressSyncAt = DateTime.now();
    _lastWatchProgressSyncMid = account.mid;
    return (
      total: total,
      updated: updates.length - completed,
      completed: completed,
      retained: retained,
      unmatched: unmatched,
      uploaded: uploaded,
      summary:
          '查询 ${scanResult.pages} 页，${scanResult.rows} 条历史 · ${scanResult.stop.label}\n'
          '按分 P 序号补匹配 ${scanResult.matchedByPage.length} 个',
      details: details,
      unmatchedEntries: unmatchedEntries,
    );
  }

  /// On-demand status check for unmatched ordinary uploads, deduplicated by
  /// `aid` and capped at [maxUniqueAids] requests to avoid triggering rate
  /// limits.
  Future<Map<int, String>> diagnoseArchiveStatuses(
    Iterable<BiliDownloadEntryInfo> entries, {
    LoginAccount? account,
    int maxUniqueAids = 20,
  }) async {
    final byAid = <int, BiliDownloadEntryInfo>{};
    for (final entry in entries) {
      if (entry.ep != null || entry.avid <= 0) continue;
      byAid.putIfAbsent(entry.avid, () => entry);
      if (byAid.length >= maxUniqueAids) break;
    }

    final result = <int, String>{};
    for (final pair in byAid.entries) {
      final status = await VideoHttp.videoStatus(
        aid: pair.value.avid,
        bvid: pair.value.bvid,
        account: account,
      );
      result[pair.key] = describeArchiveStatus(status.code, status.message);
    }
    return result;
  }

  /// On-demand targeted lookup for unmatched entries using Bilibili's history
  /// search API. Candidates are still verified strictly through
  /// [matchHistoryItems] (never trusting title alone).
  Future<WatchProgressSearchRecoveryResult> recoverUnmatchedFromHistorySearch(
    LoginAccount account,
    Iterable<BiliDownloadEntryInfo> unmatchedEntries, {
    int maxQueries = 10,
  }) async {
    await waitForInitialization;
    final list = unmatchedEntries.toList();
    if (list.isEmpty) {
      return (
        searched: 0,
        matched: 0,
        updated: 0,
        completed: 0,
        retained: 0,
        recoveredEntries: Set<BiliDownloadEntryInfo>.identity(),
      );
    }

    final targets = list.map(_toHistoryTarget).toList();
    final keywords = <String>{};
    for (final entry in list) {
      final rawTitle = entry.title.trim();
      if (rawTitle.isEmpty) continue;
      final keyword = rawTitle.length > 24
          ? rawTitle.substring(0, 24).trim()
          : rawTitle;
      if (keyword.isNotEmpty) {
        keywords.add(keyword);
      }
      if (keywords.length >= maxQueries) break;
    }

    final matches = Map<BiliDownloadEntryInfo, int?>.identity();
    var searched = 0;
    for (final keyword in keywords) {
      if (matches.length == targets.length) break;
      _checkWatchProgressAccount(account);
      searched++;
      final res = await UserHttp.searchHistory(
        pn: 1,
        keyword: keyword,
        account: account,
      );
      _checkWatchProgressAccount(account);
      if (!res.isSuccess) continue;
      final items = res.data.list;
      if (items == null || items.isEmpty) continue;
      matchHistoryItems<BiliDownloadEntryInfo>(
        targets: targets,
        items: items,
        existingMatches: matches,
      );
    }

    final currentEntries = Set<BiliDownloadEntryInfo>.identity()
      ..addAll(downloadList);
    final updates = <String, int>{};
    final recovered = Set<BiliDownloadEntryInfo>.identity();
    var completed = 0, retained = 0;
    final mid = account.mid;
    for (final pair in matches.entries) {
      final entry = pair.key;
      if (!currentEntries.contains(entry)) continue;
      recovered.add(entry);
      final cloud = pair.value;
      final local = _watchProgress.read(
        entry.cid,
        entry.totalTimeMilli,
        mid: mid,
      );
      final next = DownloadWatchProgress.farther(local, cloud);
      if (next != null && next != local) {
        updates[DownloadWatchProgress.key(entry.cid, mid)] = next;
        if (next == DownloadWatchProgress.completed) completed++;
      } else if (local != cloud && local != null) {
        retained++;
      }
    }
    if (updates.isNotEmpty) {
      await GStorage.watchProgress.putAll(updates);
    }

    return (
      searched: searched,
      matched: recovered.length,
      updated: updates.length - completed,
      completed: completed,
      retained: retained,
      recoveredEntries: recovered,
    );
  }

  static void _checkWatchProgressAccount(LoginAccount account) {
    if (!identical(account, Accounts.history)) {
      throw StateError('观看历史账号已切换，请重新同步');
    }
  }

  var cachePlayInfo = Pref.cachePlayInfo;
  void toggleCachePlayInfo() {
    cachePlayInfo = !cachePlayInfo;
    GStorage.setting.put(SettingBoxKey.cachePlayInfo, cachePlayInfo);
  }

  @override
  void onInit() {
    super.onInit();
    _watchProgressSubscriptions = [
      GStorage.watchProgress.watch().listen(_notifyWatchProgress),
      Accounts.account.watch().listen(_notifyWatchProgress),
    ];
    initDownloadList();
  }

  void _notifyWatchProgress(Object? _) => _watchProgressRevision.value++;

  @override
  void onClose() {
    for (final subscription in _watchProgressSubscriptions) {
      unawaited(subscription.cancel());
    }
    _watchProgressRevision.dispose();
    super.onClose();
  }

  void initDownloadList() {
    waitForInitialization = _readDownloadList();
  }

  Future<void> _readDownloadList() async {
    downloadList.clear();
    final downloadDir = Directory(await _getDownloadPath());
    await for (final dir in downloadDir.list()) {
      if (dir is Directory) {
        downloadList.addAll(await _readDownloadDirectory(dir));
      }
    }
    downloadList.sort((a, b) => b.timeUpdateStamp.compareTo(a.timeUpdateStamp));
  }

  @pragma('vm:notify-debugger-on-exception')
  Future<List<BiliDownloadEntryInfo>> _readDownloadDirectory(
    Directory pageDir,
  ) async {
    final result = <BiliDownloadEntryInfo>[];

    if (!pageDir.existsSync()) {
      return result;
    }

    await for (final entryDir in pageDir.list()) {
      if (entryDir is Directory) {
        final entryDirPath = entryDir.path;
        final entryFile = File(path.join(entryDirPath, _entryFile));
        if (entryFile.existsSync()) {
          try {
            final entryJson = await entryFile.readAsString();
            final entry =
                BiliDownloadEntryInfo.fromJson(
                    jsonDecode(entryJson),
                    entryDirPath,
                  )
                  ..pageDirPath = pageDir.path
                  ..entryDirPath = entryDirPath;
            if (entry.isCompleted) {
              result.add(entry);
            } else {
              waitDownloadQueue.add(entry..status = DownloadStatus.wait);
            }
          } catch (_) {
            if (kDebugMode) rethrow;
          }
        }
      }
    }

    return result;
  }

  void downloadVideo({
    required Part page,
    VideoDetailData? videoDetail,
    ugc.EpisodeItem? videoArc,
    required VideoQuality videoQuality,
    required AudioQuality audioQuality,
    SeasonInfo? seasonInfo,
    required bool audioOnly,
  }) {
    final cid = page.cid!;
    if (downloadList.indexWhere((e) => e.cid == cid) != -1) {
      return;
    }
    if (waitDownloadQueue.indexWhere((e) => e.cid == cid) != -1) {
      return;
    }
    final pageData = PageInfo(
      cid: cid,
      page: page.page!,
      from: page.from,
      part: page.part,
      vid: page.vid,
      hasAlias: false,
      tid: 0,
      width: 0,
      height: 0,
      rotate: 0,
      downloadTitle: '视频已缓存完成',
      downloadSubtitle: videoDetail?.title ?? videoArc!.title,
    );
    final currentTime = DateTime.now().millisecondsSinceEpoch;
    final entry = BiliDownloadEntryInfo(
      mediaType: 2,
      hasDashAudio: false,
      audioOnly: audioOnly,
      isCompleted: false,
      totalBytes: 0,
      downloadedBytes: 0,
      title: videoDetail?.title ?? videoArc!.title!,
      typeTag: videoQuality.code.toString(),
      cover: (videoDetail?.pic ?? videoArc!.cover!).http2https,
      preferedVideoQuality: videoQuality.code,
      preferedAudioQuality: audioQuality.code,
      qualityPithyDescription: videoQuality.desc,
      audioQualityPithyDescription: audioQuality.desc,
      guessedTotalBytes: 0,
      totalTimeMilli: (page.duration ?? 0) * 1000,
      danmakuCount:
          videoDetail?.stat?.danmaku ?? videoArc?.arc?.stat?.danmaku ?? 0,
      timeUpdateStamp: currentTime,
      timeCreateStamp: currentTime,
      canPlayInAdvance: true,
      interruptTransformTempFile: false,
      avid: videoDetail?.aid ?? videoArc!.aid!,
      spid: 0,
      seasonId: null,
      ep: null,
      source: null,
      bvid: videoDetail?.bvid ?? videoArc!.bvid!,
      ownerId: videoDetail?.owner?.mid ?? videoArc?.arc?.author?.mid,
      ownerName: videoDetail?.owner?.name ?? videoArc?.arc?.author?.name,
      pageData: pageData,
      seasonInfo: seasonInfo,
    );
    _createDownload(entry);
  }

  void downloadBangumi({
    required int index,
    required PgcInfoModel pgcItem,
    required pgc.EpisodeItem episode,
    required VideoQuality quality,
    required AudioQuality audioQuality,
    required bool audioOnly,
  }) {
    final cid = episode.cid!;
    if (downloadList.indexWhere((e) => e.cid == cid) != -1) {
      return;
    }
    if (waitDownloadQueue.indexWhere((e) => e.cid == cid) != -1) {
      return;
    }
    final currentTime = DateTime.now().millisecondsSinceEpoch;
    final source = SourceInfo(
      avId: episode.aid!,
      cid: cid,
    );
    final ep = EpInfo(
      avId: source.avId,
      page: index,
      danmaku: source.cid,
      cover: episode.cover!,
      episodeId: episode.id!,
      index: episode.title!,
      indexTitle: episode.longTitle ?? '',
      showTitle: episode.showTitle,
      from: episode.from ?? 'bangumi',
      seasonType: pgcItem.type ?? (episode.from == 'pugv' ? -1 : 0),
      width: 0,
      height: 0,
      rotate: 0,
      link: episode.link ?? '',
      bvid: episode.bvid ?? IdUtils.av2bv(source.avId),
      sortIndex: index,
    );
    final entry = BiliDownloadEntryInfo(
      mediaType: 2,
      hasDashAudio: false,
      audioOnly: audioOnly,
      isCompleted: false,
      totalBytes: 0,
      downloadedBytes: 0,
      title: pgcItem.seasonTitle ?? pgcItem.title ?? '',
      typeTag: quality.code.toString(),
      cover: episode.cover!,
      preferedVideoQuality: quality.code,
      preferedAudioQuality: audioQuality.code,
      qualityPithyDescription: quality.desc,
      audioQualityPithyDescription: audioQuality.desc,
      guessedTotalBytes: 0,
      totalTimeMilli:
          (episode.duration ?? 0) *
          (episode.from == 'pugv' ? 1000 : 1), // pgc millisec,, pugv sec
      danmakuCount: pgcItem.stat?.danmaku ?? 0,
      timeUpdateStamp: currentTime,
      timeCreateStamp: currentTime,
      canPlayInAdvance: true,
      interruptTransformTempFile: false,
      spid: 0,
      seasonId: pgcItem.seasonId!.toString(),
      bvid: episode.bvid ?? IdUtils.av2bv(source.avId),
      avid: source.avId,
      ep: ep,
      source: source,
      ownerId: pgcItem.upInfo?.mid,
      ownerName: pgcItem.upInfo?.uname,
      pageData: null,
    );
    _createDownload(entry);
  }

  Future<void> _createDownload(BiliDownloadEntryInfo entry) async {
    final entryDir = await _getDownloadEntryDir(entry);
    final entryDirPath = entryDir.path;
    final entryJsonFile = File(path.join(entryDirPath, _entryFile));
    await entryJsonFile.writeAsString(jsonEncode(entry.toJson()));
    entry
      ..pageDirPath = entryDir.parent.path
      ..entryDirPath = entryDirPath
      ..status = DownloadStatus.wait;
    waitDownloadQueue.add(entry);
    if (curDownload.value?.status.isDownloading != true) {
      queueDownload(entry);
    }
  }

  Future<Directory> _getDownloadEntryDir(BiliDownloadEntryInfo entry) async {
    late final String dirName;
    late final String pageDirName;
    if (entry.ep case final ep?) {
      dirName = 's_${entry.seasonId}';
      pageDirName = ep.episodeId.toString();
    } else if (entry.pageData case final page?) {
      dirName = entry.avid.toString();
      pageDirName = 'c_${page.cid}';
    }
    final pageDir = Directory(
      path.join(await _getDownloadPath(), dirName, pageDirName),
    );
    if (!pageDir.existsSync()) {
      await pageDir.create(recursive: true);
    }
    return pageDir;
  }

  static Future<String> _getDownloadPath() async {
    final dir = Directory(downloadPath);
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    return dir.path;
  }

  Future<void> queueDownload(BiliDownloadEntryInfo entry) {
    return _downloadLock.synchronized(() => _prepareDownload(entry));
  }

  Future<void> _prepareDownload(BiliDownloadEntryInfo entry) async {
    await _downloadManager?.cancel(isDelete: false);
    await _audioDownloadManager?.cancel(isDelete: false);
    _downloadManager = null;
    _audioDownloadManager = null;
    if (curDownload.value case final curEntry?) {
      if (curEntry.status.isDownloading) {
        curEntry.status = .pause;
      }
    }

    _curCid = entry.cid;
    curDownload.value = entry;
    waitDownloadQueue.refresh();
    await _startDownload(entry);
  }

  Future<bool> downloadDanmaku({
    required BiliDownloadEntryInfo entry,
    bool isUpdate = false,
  }) async {
    final cid = entry.pageData?.cid ?? entry.source?.cid;
    if (cid == null) return false;
    final danmakuFile = File(
      path.join(entry.entryDirPath, PathUtils.danmakuName),
    );
    if (isUpdate || !danmakuFile.existsSync()) {
      try {
        if (!isUpdate) {
          _updateCurStatus(DownloadStatus.getDanmaku);
        }
        final seg = (entry.totalTimeMilli / DmUtils.segLength).ceil();
        if (seg <= 0) {
          throw StateError('Invalid danmaku segment count: $seg');
        }

        final danmaku = (await DmGrpc.dmSegMobile(
          cid: cid,
          segmentIndex: 1,
        )).data;
        for (var start = 2; start <= seg; start += _maxDanmakuConcurrency) {
          final end = start + _maxDanmakuConcurrency - 1;
          final responses = await Future.wait([
            for (var index = start; index <= seg && index <= end; index++)
              DmGrpc.dmSegMobile(cid: cid, segmentIndex: index),
          ]);
          for (final response in responses) {
            danmaku.elems.addAll(response.data.elems);
          }
          responses.clear();
        }
        await danmakuFile.writeAsBytes(danmaku.writeToBuffer());

        return true;
      } catch (e) {
        if (!isUpdate) {
          _updateCurStatus(DownloadStatus.failDanmaku);
        }
        if (kDebugMode) SmartDialog.showToast(e.toString());
        return false;
      }
    }
    return true;
  }

  Future<bool> _downloadCover({
    required BiliDownloadEntryInfo entry,
  }) async {
    try {
      final filePath = path.join(entry.entryDirPath, PathUtils.coverName);
      if (File(filePath).existsSync()) {
        return true;
      }
      final file = (await CacheManager.manager.getFileFromCache(
        entry.cover,
      ))?.file;
      if (file != null) {
        await file.copy(filePath);
      } else {
        await Request.dio.download(entry.cover, filePath);
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> updateSegments(BiliDownloadEntryInfo entry) {
    if (entry.pageData != null) {
      return updateUgcSegments(entry);
    } else {
      return updatePgcSegmentsAndVolume(entry);
    }
  }

  Future<bool> updateUgcSegments(BiliDownloadEntryInfo entry) async {
    final res = await SponsorBlock.getSkipSegments(
      bvid: entry.bvid,
      cid: entry.pageData!.cid,
    );
    if (res case Success(:final response)) {
      if (response.isNotEmpty) {
        entry.segments = response;
        await _updateBiliDownloadEntryJson(entry);
      }
      return true;
    }
    return false;
  }

  Future<bool> updatePgcSegmentsAndVolume(BiliDownloadEntryInfo entry) async {
    final ep = entry.ep;
    if (ep == null) return false;
    final res = await VideoHttp.videoUrl(
      avid: entry.avid,
      bvid: entry.bvid,
      cid: entry.cid,
      seasonId: entry.seasonId,
      epid: ep.episodeId,
      qn: entry.preferedVideoQuality,
      tryLook: false,
      videoType: switch (ep.from) {
        'pugv' => .pugv,
        _ => .pgc,
      },
      voiceBalance: true,
    );
    if (res case Success(:final response)) {
      bool needsUpdate = false;

      final clipInfoList = response.clipInfoList;
      if (clipInfoList != null && clipInfoList.isNotEmpty) {
        entry.segments = clipInfoList;
        needsUpdate = true;
      }

      final volume = response.volume;
      if (volume != null) {
        entry.volume = volume;
        needsUpdate = true;
      }

      if (needsUpdate) {
        await _updateBiliDownloadEntryJson(entry);
      }
      return true;
    }
    return false;
  }

  Future<bool> updatePlayInfo(BiliDownloadEntryInfo entry) async {
    try {
      final pageData = entry.pageData;
      if (pageData == null) return true;
      final res = await VideoHttp.playInfo(
        bvid: entry.bvid,
        cid: pageData.cid,
      );
      if (res case Success(:final response)) {
        bool needsUpdate = false;

        final viewPoints = response.viewPoints;
        if (viewPoints != null && viewPoints.isNotEmpty) {
          entry.viewPoints = viewPoints;
          needsUpdate = true;
        }

        final subtitles =
            response.subtitle?.subtitles ??
            (!Accounts.main.isLogin
                ? DmGrpc.dmViewToSubtitle(
                    (await DmGrpc.dmView(
                      entry.avid,
                      pageData.cid,
                    )).dataOrNull,
                  )
                : null);

        if (subtitles != null && subtitles.isNotEmpty) {
          entry.subtitles = subtitles
              .map((e) => e.toLocal(entry.entryDirPath))
              .toList();
          needsUpdate = true;
          Future.wait(subtitles.map((sub) => _downloadSubtitle(entry, sub)));
        }

        if (needsUpdate) {
          await _updateBiliDownloadEntryJson(entry);
        }

        return true;
      }
      return false;
    } catch (e, s) {
      if (kDebugMode) debugPrint('$e\n\n$s');
      return false;
    }
  }

  Future<void> _downloadSubtitle(
    BiliDownloadEntryInfo entry,
    Subtitle sub,
  ) async {
    try {
      final bytes = await SubtitleUtils.getSubtitle(sub.subtitleUrl!);
      if (bytes == null) return;
      final file = File(sub.toPath(entry.entryDirPath));
      if (!file.existsSync()) await file.create(recursive: true);
      file.writeAsBytes(bytes);
    } catch (e, s) {
      if (kDebugMode) debugPrint('$e\n\n$s');
    }
  }

  Future<bool> updateVolume(BiliDownloadEntryInfo entry) {
    if (entry.pageData != null) {
      return updateUgcVolume(entry);
    } else {
      return updatePgcSegmentsAndVolume(entry);
    }
  }

  Future<bool> updateUgcVolume(BiliDownloadEntryInfo entry) async {
    assert(entry.ep == null);
    final res = await VideoHttp.videoUrl(
      avid: entry.avid,
      bvid: entry.bvid,
      cid: entry.cid,
      qn: entry.preferedVideoQuality,
      tryLook: false,
      videoType: .ugc,
      voiceBalance: true,
    );
    if (res case Success(:final response)) {
      final volume = response.volume;
      if (volume != null) {
        entry.volume = volume;
        await _updateBiliDownloadEntryJson(entry);
      }
      return true;
    }
    return false;
  }

  Future<bool> updateSeasonInfo(
    BiliDownloadEntryInfo entry, {
    bool refresh = false,
  }) {
    if (entry.pageData != null) {
      return updateUgcSeasonInfo(entry, refresh: refresh);
    } else {
      return Future.syncValue(true);
    }
  }

  void refreshIfUpdated(bool isSuccess) {
    if (isSuccess) flagNotifier.refresh();
  }

  Future<bool> updateUgcSeasonInfo(
    BiliDownloadEntryInfo entry, {
    bool refresh = false,
  }) async {
    assert(entry.ep == null);
    try {
      final bvid = entry.bvid;
      final res = await VideoHttp.videoIntro(bvid: bvid);
      if (res case Success(:final response)) {
        if (response.hasSeason) {
          int indexInSeason = 0;
          for (final section in response.ugcSeason!.sections!) {
            for (final episode in section.episodes!) {
              if (episode.bvid == bvid) {
                entry.seasonInfo = response.seasonInfo(indexInSeason);
                await _updateBiliDownloadEntryJson(entry);
                if (refresh) flagNotifier.refresh();
                return true;
              }
              indexInSeason++;
            }
          }
        }
        return true;
      }
    } catch (_) {
      if (kDebugMode) rethrow;
    }
    return false;
  }

  Future<void> _startDownload(BiliDownloadEntryInfo entry) async {
    try {
      if (!entry.audioOnly && !await downloadDanmaku(entry: entry)) {
        return;
      }

      // ugc segments
      if (entry.pageData != null && Pref.enableSponsorBlock) {
        updateUgcSegments(entry);
      }

      _updateCurStatus(DownloadStatus.getPlayUrl);

      final noSegmentBefore = entry.segments == null;
      final noVolumeBefore = entry.volume == null;

      final qaBefore = entry.preferedVideoQuality;
      final mediaFileInfo = await DownloadHttp.getVideoUrl(
        entry: entry,
        ep: entry.ep,
        source: entry.source,
        pageData: entry.pageData,
      );
      if (qaBefore != entry.preferedVideoQuality) waitDownloadQueue.refresh();

      // pgc segments, volume
      if ((noSegmentBefore && entry.segments != null) ||
          (noVolumeBefore && entry.volume != null)) {
        await _updateBiliDownloadEntryJson(entry);
      }

      final videoDir = Directory(path.join(entry.entryDirPath, entry.typeTag));
      if (!videoDir.existsSync()) {
        await videoDir.create(recursive: true);
      }

      final mediaJsonFile = File(path.join(videoDir.path, _indexFile));
      await Future.wait([
        mediaJsonFile.writeAsString(jsonEncode(mediaFileInfo.toJson())),
        _downloadCover(entry: entry),
        if (cachePlayInfo) updatePlayInfo(entry),
      ]);

      if (curDownload.value?.cid != entry.cid) {
        return;
      }

      switch (mediaFileInfo) {
        case Type1 mediaFileInfo:
          final first = mediaFileInfo.segmentList.first;
          _downloadManager = DownloadManager(
            url: first.url,
            path: path.join(videoDir.path, PathUtils.videoNameType1),
            onReceiveProgress: _onReceive,
            onDone: _onDone,
          );
          break;
        case Type2 mediaFileInfo:
          _downloadManager = DownloadManager(
            url: mediaFileInfo.video.first.baseUrl,
            path: path.join(videoDir.path, PathUtils.videoNameType2),
            onReceiveProgress: _onReceive,
            onDone: _onDone,
          );
          final audio = mediaFileInfo.audio;
          if (audio != null && audio.isNotEmpty) {
            _audioDownloadManager = DownloadManager(
              url: audio.first.baseUrl,
              path: path.join(videoDir.path, PathUtils.audioNameType2),
              onReceiveProgress: null,
              onDone: _onAudioDone,
            );
          }
          late final first = mediaFileInfo.video.first;
          entry.pageData
            ?..width = first.width
            ..height = first.height;
          entry.ep
            ?..width = first.width
            ..height = first.height;
          _updateBiliDownloadEntryJson(entry);
          break;
        default:
          break;
      }
    } catch (e, s) {
      _updateCurStatus(e is DownloadStatus ? e : DownloadStatus.failPlayUrl);
      if (kDebugMode) {
        debugPrint('get download url error: $e\n\n$s');
      }
    }
  }

  Future<void> _updateBiliDownloadEntryJson(BiliDownloadEntryInfo entry) {
    final entryJsonFile = File(path.join(entry.entryDirPath, _entryFile));
    return entryJsonFile.writeAsString(jsonEncode(entry.toJson()));
  }

  void _onReceive(int progress, int total) {
    if (curDownload.value case final entry?) {
      if (progress == 0 && total != 0) {
        _updateBiliDownloadEntryJson(entry..totalBytes = total);
      }
      entry
        ..downloadedBytes = progress
        ..status = DownloadStatus.downloading;
      curDownload.refresh();
    }
  }

  void _onDone([Object? error]) {
    if (error != null) {
      _updateCurStatus(_downloadManager?.status ?? DownloadStatus.pause);
      return;
    }

    final status = switch (_audioDownloadManager?.status) {
      DownloadStatus.downloading => DownloadStatus.audioDownloading,
      DownloadStatus.failDownload => DownloadStatus.failDownloadAudio,
      _ => _downloadManager?.status ?? DownloadStatus.pause,
    };
    _updateCurStatus(status);

    if (curDownload.value case final curEntryInfo?) {
      curEntryInfo.downloadedBytes = curEntryInfo.totalBytes;
      if (status == DownloadStatus.completed) {
        _completeDownload();
      } else {
        _updateBiliDownloadEntryJson(curEntryInfo);
      }
    }
  }

  void _onAudioDone([Object? error]) {
    if (_downloadManager?.status == DownloadStatus.completed) {
      if (error == null) {
        _completeDownload();
      } else {
        final status = _audioDownloadManager?.status ?? DownloadStatus.pause;
        _updateCurStatus(
          status == DownloadStatus.failDownload
              ? DownloadStatus.failDownloadAudio
              : status,
        );
      }
    }
  }

  Future<void> _completeDownload() async {
    final entry = curDownload.value;
    if (entry == null) {
      return;
    }
    entry
      ..downloadedBytes = entry.totalBytes
      ..isCompleted = true;
    await _updateBiliDownloadEntryJson(entry);
    waitDownloadQueue.remove(entry);
    downloadList.insert(0, entry);
    flagNotifier.refresh();
    _curCid = null;
    curDownload.value = null;
    _downloadManager = null;
    _audioDownloadManager = null;
    nextDownload();
  }

  void nextDownload() {
    if (waitDownloadQueue.isNotEmpty) {
      queueDownload(waitDownloadQueue.first);
    }
  }

  Future<void> deleteDownload({
    required BiliDownloadEntryInfo entry,
    bool removeList = false,
    bool removeQueue = false,
    bool refresh = true,
    bool downloadNext = true,
  }) async {
    if (removeList) {
      final index = downloadList.indexWhere((item) => identical(item, entry));
      if (index == -1) return;
      downloadList.removeAt(index);
      await _watchProgress.delete([entry.cid]);
    }
    if (removeQueue) {
      waitDownloadQueue.remove(entry);
    }
    if (curDownload.value?.cid == entry.cid) {
      await cancelDownload(
        isDelete: true,
        downloadNext: downloadNext,
      );
    }
    final downloadDir = Directory(entry.pageDirPath);
    if (downloadDir.existsSync()) {
      if (!await downloadDir.lengthGte(2)) {
        await downloadDir.tryDel(recursive: true);
      } else {
        final entryDir = Directory(entry.entryDirPath);
        if (entryDir.existsSync()) {
          await entryDir.tryDel(recursive: true);
        }
      }
    }
    if (refresh) {
      flagNotifier.refresh();
    }
  }

  Future<void> deletePage({
    required String pageDirPath,
    bool refresh = true,
  }) async {
    final cids = <int>[];
    downloadList.removeWhere((e) {
      if (e.pageDirPath != pageDirPath) return false;
      cids.add(e.cid);
      return true;
    });
    await _watchProgress.delete(cids);
    await Directory(pageDirPath).tryDel(recursive: true);
    if (refresh) {
      flagNotifier.refresh();
    }
  }

  Future<void> cancelDownload({
    required bool isDelete,
    bool downloadNext = true,
  }) async {
    await _downloadManager?.cancel(isDelete: isDelete);
    await _audioDownloadManager?.cancel(isDelete: isDelete);
    _downloadManager = null;
    _audioDownloadManager = null;
    if (!isDelete) {
      final entry = curDownload.value;
      if (entry != null) {
        await _updateBiliDownloadEntryJson(entry);
      }
    }
    if (isDelete) {
      _curCid = null;
      curDownload.value = null;
    } else {
      _updateCurStatus(DownloadStatus.pause);
    }
    if (downloadNext) {
      nextDownload();
    }
  }
}

typedef SetNotifier = Set<VoidCallback>;

extension SetNotifierExt on SetNotifier {
  void refresh() {
    for (final i in this) {
      i();
    }
  }
}
