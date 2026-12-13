import 'package:PiliPlus/services/download/history_scan.dart';
import 'dart:io';

import 'package:PiliPlus/models_new/history/data.dart';
import 'package:PiliPlus/services/download/watch_progress.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  group('offline history matching', () {
    PartMatch match({int? cid, int? aid = 101, int? page = 2, String? bv}) =>
        matchPart(
          aid: 101, bvid: 'BVtest', cid: 202, page: 2,
          remoteAid: aid, remoteBvid: bv, remoteCid: cid, remotePage: page,
        );

    test('exact cid and conflicting ids', () {
      expect(match(cid: 202, page: 1), PartMatch.exact);
      expect(match(cid: 202, aid: 102), PartMatch.conflict);
      expect(match(cid: 202, bv: 'BVother'), PartMatch.conflict);
    });
    test('missing cid requires both video and page', () {
      expect(match(), PartMatch.byPage);
      expect(match(cid: 0, aid: null, bv: 'BVtest'), PartMatch.byPage);
      expect(match(aid: null), PartMatch.unrelated);
      expect(match(page: null), PartMatch.missingId);
      expect(match(page: 0), PartMatch.missingId);
    });
    test('never borrow a sibling position', () {
      expect(match(cid: 203), PartMatch.otherPart);
      expect(match(page: 1), PartMatch.otherPart);
      expect(match(aid: 102, bv: 'BVtest'), PartMatch.conflict);
    });
    test('distinguish repeated, invalid and exhausted cursors', () {
      final scan = HistoryScan();
      const first = (max: 11, viewAt: 200, business: 'archive');
      expect(scan.advance(first, fromServer: true), isNull);
      expect(scan.advance(first, fromServer: true), ScanStop.repeat);
      const back = (max: 10, viewAt: 201, business: 'archive');
      expect(scan.advance(back, fromServer: true), ScanStop.reversed);
      const zero = (max: 0, viewAt: 0, business: null);
      expect(scan.advance(zero, fromServer: false), ScanStop.invalid);
      expect(scan.advance(zero, fromServer: true), ScanStop.end);
    });
  });

  late Directory tempDir;
  late Box<int> box;
  late DownloadWatchProgress progress;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp(
      'piliplus-watch-progress-test-',
    );
    Hive.init(tempDir.path);
    box = await Hive.openBox<int>('watchProgress');
    progress = DownloadWatchProgress(box);
  });

  setUp(() => box.clear());

  tearDownAll(() async {
    await Hive.close();
    await tempDir.delete(recursive: true);
  });

  test('account isolation and legacy merge', () async {
    await box.put('10', 30000);
    await box.put(DownloadWatchProgress.key(10, 1), 60000);
    await box.put(DownloadWatchProgress.key(10, 2), 10000);

    expect(progress.read(10, 100000, mid: 1), 60000);
    expect(progress.read(10, 100000, mid: 2), 30000);
    expect(progress.read(10, 100000, mid: null), 30000);
    expect(progress.read(11, 100000, mid: 1), isNull);
  });

  test('legacy and new completion semantics', () async {
    await box.put('11', 99800);
    expect(progress.read(11, 100000, mid: 1), DownloadWatchProgress.completed);

    await box.put(
      DownloadWatchProgress.key(12, 1),
      DownloadWatchProgress.completed,
    );
    expect(progress.read(12, 100000, mid: 1), DownloadWatchProgress.completed);

    await box.put(DownloadWatchProgress.key(12, null), 99999);
    expect(progress.read(12, 100000, mid: null), 99999);
  });

  test('farther, position clamping, and reachedEnd guards', () {
    expect(
      DownloadWatchProgress.farther(DownloadWatchProgress.completed, 500),
      DownloadWatchProgress.completed,
    );
    expect(DownloadWatchProgress.farther(5000, 4000), 5000);
    expect(DownloadWatchProgress.position(0, 100000), isNull);
    expect(DownloadWatchProgress.position(100000, 100000), 99999);
    expect(DownloadWatchProgress.reachedEnd(50000, 100000), isFalse);
    expect(DownloadWatchProgress.reachedEnd(99500, 100000), isTrue);
    expect(DownloadWatchProgress.reachedEnd(100, 500), isFalse);
    expect(DownloadWatchProgress.reachedEnd(10000, 0), isFalse);
  });

  test(
    'delete clears legacy and all account keys for target cids only',
    () async {
      await box.put('10', 30000);
      await box.put(DownloadWatchProgress.key(10, 1), 60000);
      await box.put(DownloadWatchProgress.key(10, 2), 10000);
      await box.put('11', 99800);
      await box.put(
        DownloadWatchProgress.key(12, 1),
        DownloadWatchProgress.completed,
      );

      await progress.delete([10, 11]);

      expect(progress.read(10, 100000, mid: 1), isNull);
      expect(progress.read(10, 100000, mid: 2), isNull);
      expect(progress.read(11, 100000, mid: null), isNull);
      expect(
        progress.read(12, 100000, mid: 1),
        DownloadWatchProgress.completed,
      );
    },
  );

  test('HistoryData cursor parses optional and empty business safely', () {
    final full = HistoryData.fromJson({
      'cursor': {'max': 123, 'view_at': 1700000000, 'business': 'archive'},
      'list': const [],
    });
    expect(full.cursor, (max: 123, viewAt: 1700000000, business: 'archive'));

    final missingBusiness = HistoryData.fromJson({
      'cursor': {'max': 456, 'view_at': 1700000001},
      'list': const [],
    });
    expect(missingBusiness.cursor, (
      max: 456,
      viewAt: 1700000001,
      business: null,
    ));

    final endCursor = HistoryData.fromJson({
      'cursor': {'max': 0, 'view_at': 0, 'business': ''},
      'list': const [],
    });
    expect(endCursor.cursor, (max: 0, viewAt: 0, business: null));
  });
}
