import 'dart:async';

import 'package:PiliPlus/http/api.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/services/download/pending_heartbeat_store.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;

export 'package:PiliPlus/services/download/pending_heartbeat_store.dart';

typedef HeartBeatReportOutcome = ({
  HeartBeatSendResult result,
  int? code,
  bool queued,
});

abstract final class PendingHeartBeatQueue {
  static PendingHeartBeatStore? _store;
  static StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  static AppLifecycleListener? _lifecycleListener;
  static Timer? _reconnectTimer;
  static bool _initialized = false;
  static bool? _isOnline;

  static PendingHeartBeatStore get _queue =>
      _store ??= PendingHeartBeatStore(GStorage.localCache);

  static bool isOfflineResult(List<ConnectivityResult> results) =>
      results.isNotEmpty &&
      results.every((result) => result == ConnectivityResult.none);

  static void init() {
    if (_initialized) return;
    _initialized = true;
    _queue;
    unawaited(_initConnectivity());
    try {
      _connectivitySub = Connectivity().onConnectivityChanged.listen(
        _onConnectivityChanged,
        onError: (_) {},
      );
    } catch (_) {}
    try {
      _lifecycleListener = AppLifecycleListener(
        onResume: () {
          if (_isOnline != false) {
            unawaited(flush());
          }
        },
      );
    } catch (_) {}
  }

  static void dispose() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    unawaited(_connectivitySub?.cancel());
    _connectivitySub = null;
    _lifecycleListener?.dispose();
    _lifecycleListener = null;
    _initialized = false;
  }

  static Future<void> _initConnectivity() async {
    try {
      final results = await Connectivity().checkConnectivity();
      _isOnline = !isOfflineResult(results);
    } catch (_) {
      _isOnline = true;
    }
    if (_isOnline != false) {
      unawaited(flush());
    }
  }

  static void _onConnectivityChanged(List<ConnectivityResult> results) {
    final online = !isOfflineResult(results);
    _isOnline = online;
    _reconnectTimer?.cancel();
    if (!online) return;
    // Wait briefly after exiting a tunnel so DNS/TLS stabilizes.
    _reconnectTimer = Timer(const Duration(seconds: 2), () {
      unawaited(flush());
    });
  }

  static Future<HeartBeatReportOutcome> report({
    required LoginAccount account,
    Object? aid,
    Object? bvid,
    required Object cid,
    required Object progress,
    Object? epid,
    Object? seasonId,
    Object? subType,
    required VideoType videoType,
    bool isTerminal = false,
  }) async {
    if (Pref.historyPause) {
      return (result: HeartBeatSendResult.dropError, code: null, queued: false);
    }
    final cidInt = PendingHeartBeat.asInt(cid);
    final progressInt = PendingHeartBeat.asInt(progress);
    if (cidInt == null ||
        cidInt <= 0 ||
        progressInt == null ||
        progressInt == 0 ||
        progressInt < -1) {
      final res = await _postRaw(
        aid: aid,
        bvid: bvid,
        cid: cid,
        progress: progress,
        epid: epid,
        seasonId: seasonId,
        subType: subType,
        videoType: videoType,
        account: account,
      );
      final code = res.data is Map && res.data['code'] is int
          ? res.data['code'] as int
          : null;
      return (
        result: PendingHeartBeatStore.classifyStatus(res.statusCode, res.data),
        code: code,
        queued: false,
      );
    }

    final item = PendingHeartBeat(
      mid: account.mid,
      cid: cidInt,
      progress: progressInt,
      videoType: videoType,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
      aid: PendingHeartBeat.asInt(aid),
      bvid: bvid is String && bvid.isNotEmpty ? bvid : null,
      epid: PendingHeartBeat.asInt(epid),
      seasonId: PendingHeartBeat.asInt(seasonId),
      subType: PendingHeartBeat.asInt(subType),
    );

    final store = _queue;
    if (PlatformUtils.isMobile && _isOnline == false) {
      await store.record(item);
      return (
        result: HeartBeatSendResult.retryableError,
        code: null,
        queued: true,
      );
    }

    final shouldPersistAhead = isTerminal || progressInt == -1;
    int? version;
    if (shouldPersistAhead) {
      version = await store.record(item);
    }

    final (:result, :code) = await _sendItemDetailed(item, account);
    switch (result) {
      case HeartBeatSendResult.success:
        if (store.containsKey(item.key)) {
          await store.markSent(item.key, item.progress, version: version);
        }
        if (store.hasPendingFor(account.mid)) {
          unawaited(flush());
        }
        return (result: result, code: code, queued: false);
      case HeartBeatSendResult.retryableError:
        if (!shouldPersistAhead) {
          await store.record(item);
        }
        return (result: result, code: code, queued: true);
      case HeartBeatSendResult.dropError:
        if (version != null) {
          await store.removeIfVersion(item.key, version);
        }
        return (result: result, code: code, queued: false);
    }
  }

  static Future<int> flush() async {
    final account = Accounts.heartbeat;
    if (account is! LoginAccount || Pref.historyPause) {
      return 0;
    }
    final store = _queue;
    if (!store.hasPendingFor(account.mid)) {
      return 0;
    }
    if (PlatformUtils.isMobile && _isOnline == false) {
      return 0;
    }
    return store.flush(
      account.mid,
      (item) async => (await _sendItemDetailed(item, account)).result,
      shouldContinue: () =>
          identical(Accounts.heartbeat, account) && !Pref.historyPause,
    );
  }

  static Future<({HeartBeatSendResult result, int? code})> _sendItemDetailed(
    PendingHeartBeat item,
    LoginAccount account,
  ) async {
    final res = await _postRaw(
      aid: item.aid,
      bvid: item.bvid,
      cid: item.cid,
      progress: item.progress,
      epid: item.epid,
      seasonId: item.seasonId,
      subType: item.subType,
      videoType: item.videoType,
      account: account,
    );
    final code = res.data is Map && res.data['code'] is int
        ? res.data['code'] as int
        : null;
    return (
      result: PendingHeartBeatStore.classifyStatus(res.statusCode, res.data),
      code: code,
    );
  }

  static Future<Response<dynamic>> _postRaw({
    Object? aid,
    Object? bvid,
    required Object cid,
    required Object progress,
    Object? epid,
    Object? seasonId,
    Object? subType,
    required VideoType videoType,
    required LoginAccount account,
  }) {
    final isPugv = videoType == VideoType.pugv;
    return Request().post(
      Api.heartBeat,
      data: {
        if (isPugv) 'aid': ?aid else 'bvid': ?bvid,
        'cid': cid,
        'epid': ?epid,
        'sid': ?seasonId,
        'type': videoType.type,
        'sub_type': ?subType,
        'played_time': progress,
        'csrf': account.csrf,
      },
      options: Options(
        contentType: Headers.formUrlEncodedContentType,
        extra: {'account': account},
      ),
    );
  }
}
