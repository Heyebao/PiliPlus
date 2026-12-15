import 'dart:io';

import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/services/download/pending_heartbeat.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  late Directory tempDir;
  late Box<dynamic> box;
  late DateTime currentTime;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp(
      'piliplus-pending-heartbeat-test-',
    );
    Hive.init(tempDir.path);
    box = await Hive.openBox<dynamic>('localCache');
  });

  setUp(() async {
    await box.clear();
    currentTime = DateTime(2026, 12, 15, 18, 0);
  });

  tearDownAll(() async {
    await Hive.close();
    await tempDir.delete(recursive: true);
  });

  PendingHeartBeatStore createStore() =>
      PendingHeartBeatStore(box, now: () => currentTime);

  PendingHeartBeat makeItem({
    int mid = 1,
    int cid = 100,
    int progress = 60,
    VideoType videoType = VideoType.ugc,
    int? updatedAt,
    int? aid = 10,
    String? bvid = 'BV1xx',
    int? epid,
    int? seasonId,
    int? subType,
  }) => PendingHeartBeat(
    mid: mid,
    cid: cid,
    progress: progress,
    videoType: videoType,
    updatedAt: updatedAt ?? currentTime.millisecondsSinceEpoch,
    aid: aid,
    bvid: bvid,
    epid: epid,
    seasonId: seasonId,
    subType: subType,
  );

  test('deduplicates by account and cid keeping farther progress and persists', () async {
    final store = createStore();
    await store.record(makeItem(cid: 100, progress: 30));
    await store.record(makeItem(cid: 100, progress: 90));
    await store.record(makeItem(cid: 100, progress: 45));
    await store.record(makeItem(cid: 100, progress: -1));
    await store.record(makeItem(cid: 100, progress: 120));

    // Reload from Hive to verify persistence.
    final reloaded = createStore();
    final items = reloaded.pendingFor(1);
    expect(items, hasLength(1));
    expect(items.first.cid, 100);
    expect(items.first.progress, -1);
    expect(items.first.bvid, 'BV1xx');
  });

  test('markSent respects version and farther progress guards', () async {
    final store = createStore();
    final v1 = await store.record(makeItem(cid: 100, progress: 50));
    final v2 = await store.record(makeItem(cid: 100, progress: -1));

    // Older in-flight request finishing later must not clear completed entry.
    await store.markSent('1:100', 50, version: v1);
    expect(store.containsKey('1:100'), isTrue);

    // Even without version, smaller sent progress must not clear completed entry.
    await store.markSent('1:100', 80);
    expect(store.containsKey('1:100'), isTrue);

    // Matching version + progress clears it cleanly.
    await store.markSent('1:100', -1, version: v2);
    expect(store.containsKey('1:100'), isFalse);
    expect(box.get(store.storageKey), isNull);
  });

  test('flush isolates accounts, stops on retryable error, and drops permanent error', () async {
    final store = createStore();
    final base = currentTime.millisecondsSinceEpoch;
    await store.record(
      makeItem(mid: 1, cid: 101, progress: 30, updatedAt: base + 1000),
    );
    await store.record(
      makeItem(mid: 1, cid: 102, progress: 60, updatedAt: base + 2000),
    );
    await store.record(
      makeItem(mid: 1, cid: 103, progress: -1, updatedAt: base + 3000),
    );
    await store.record(
      makeItem(mid: 2, cid: 201, progress: -1, updatedAt: base + 1500),
    );

    final sentCids = <int>[];
    final uploaded = await store.flush(1, (item) async {
      sentCids.add(item.cid);
      return switch (item.cid) {
        101 => HeartBeatSendResult.success,
        102 => HeartBeatSendResult.dropError,
        103 => HeartBeatSendResult.retryableError,
        _ => HeartBeatSendResult.success,
      };
    });

    expect(sentCids, [101, 102, 103]);
    expect(uploaded, 1);
    // 101 succeeded (removed), 102 dropped (removed), 103 kept for retry.
    expect(store.pendingFor(1).map((e) => e.cid), [103]);
    // Account 2 untouched.
    expect(store.pendingFor(2).map((e) => e.cid), [201]);

    // Next flush succeeds for 103.
    final uploaded2 = await store.flush(
      1,
      (_) async => HeartBeatSendResult.success,
    );
    expect(uploaded2, 1);
    expect(store.pendingFor(1), isEmpty);
    expect(store.pendingFor(2).map((e) => e.cid), [201]);
  });

  test('flush respects shouldContinue cancellation', () async {
    final store = createStore();
    final base = currentTime.millisecondsSinceEpoch;
    await store.record(makeItem(cid: 101, progress: 30, updatedAt: base + 1000));
    await store.record(makeItem(cid: 102, progress: 60, updatedAt: base + 2000));

    var allow = true;
    final uploaded = await store.flush(
      1,
      (item) async {
        allow = false;
        return HeartBeatSendResult.success;
      },
      shouldContinue: () => allow,
    );

    expect(uploaded, 1);
    expect(store.pendingFor(1).map((e) => e.cid), [102]);
  });

  test('prunes expired and overflow entries', () async {
    final store = createStore();
    final oldTs = currentTime
        .subtract(const Duration(days: 31))
        .millisecondsSinceEpoch;
    await store.record(makeItem(cid: 1, progress: 10, updatedAt: oldTs));

    for (var i = 0; i < PendingHeartBeatStore.maxEntries + 5; i++) {
      await store.record(
        makeItem(
          cid: 1000 + i,
          progress: 20,
          updatedAt: currentTime.millisecondsSinceEpoch + i,
        ),
      );
    }

    final remaining = store.pendingFor(1);
    expect(remaining.length, PendingHeartBeatStore.maxEntries);
    expect(remaining.any((e) => e.cid == 1), isFalse);
    expect(remaining.first.cid, 1005);
    expect(remaining.last.cid, 1000 + PendingHeartBeatStore.maxEntries + 4);
  });

  test('classifyStatus and isOfflineResult handle all cases', () {
    expect(
      PendingHeartBeatStore.classifyStatus(200, {'code': 0}),
      HeartBeatSendResult.success,
    );
    expect(
      PendingHeartBeatStore.classifyStatus(-1, {'message': 'offline'}),
      HeartBeatSendResult.retryableError,
    );
    expect(
      PendingHeartBeatStore.classifyStatus(502, 'bad gateway'),
      HeartBeatSendResult.retryableError,
    );
    expect(
      PendingHeartBeatStore.classifyStatus(200, {'code': -509}),
      HeartBeatSendResult.retryableError,
    );
    expect(
      PendingHeartBeatStore.classifyStatus(200, {'code': -101}),
      HeartBeatSendResult.retryableError,
    );
    expect(
      PendingHeartBeatStore.classifyStatus(200, {'code': -400}),
      HeartBeatSendResult.dropError,
    );

    expect(
      PendingHeartBeatQueue.isOfflineResult(const [ConnectivityResult.none]),
      isTrue,
    );
    expect(
      PendingHeartBeatQueue.isOfflineResult(const [ConnectivityResult.mobile]),
      isFalse,
    );
    expect(
      PendingHeartBeatQueue.isOfflineResult(const [
        ConnectivityResult.none,
        ConnectivityResult.wifi,
      ]),
      isFalse,
    );
    expect(PendingHeartBeatQueue.isOfflineResult(const []), isFalse);
  });
}
