import 'dart:convert';
import 'dart:io';

import 'package:PiliPlus/models_new/history/data.dart';
import 'package:PiliPlus/services/download/history_scan.dart';
import 'package:PiliPlus/services/download/watch_progress.dart';
import 'package:PiliPlus/services/download/watch_progress_backup.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  group('offline history matching', () {
    PartMatch match({int? cid, int? aid = 101, int? page = 2, String? bv}) =>
        matchPart(
          aid: 101,
          bvid: 'BVtest',
          cid: 202,
          page: 2,
          remoteAid: aid,
          remoteBvid: bv,
          remoteCid: cid,
          remotePage: page,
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

    test('end-to-end scanWatchHistoryPages with realistic JSON payloads', () async {
      final targets = <HistoryMatchTarget<String>>[
        (
          entry: 'single',
          aid: 117641553446794,
          bvid: 'BV1Zgs865E48',
          cid: 43732242403,
          page: 1,
          totalTimeMilli: 213000,
          episodeBusiness: null,
          episodeId: null,
        ),
        (
          entry: 'multi-p1',
          aid: 117370450346417,
          bvid: 'BV1wha26nExs',
          cid: 42393274432,
          page: 1,
          totalTimeMilli: 1968000,
          episodeBusiness: null,
          episodeId: null,
        ),
        (
          entry: 'multi-p2',
          aid: 117370450346417,
          bvid: 'BV1wha26nExs',
          cid: 42393275746,
          page: 2,
          totalTimeMilli: 1968000,
          episodeBusiness: null,
          episodeId: null,
        ),
        (
          entry: 'pgc-ep1',
          aid: 90001,
          bvid: 'BVpgc1',
          cid: 80001,
          page: null,
          totalTimeMilli: 1440000,
          episodeBusiness: 'pgc',
          episodeId: 50001,
        ),
      ];

      final pages = <HistoryData>[
        HistoryData.fromJson({
          'cursor': {'max': 999, 'view_at': 1700000100, 'business': 'archive'},
          'list': [
            {
              'title': '什么是galgame？',
              'view_at': 1700000200,
              'progress': 37,
              'history': {
                'oid': 117641553446794,
                'bvid': 'BV1Zgs865E48',
                'cid': 43732242403,
                'page': 1,
                'business': 'archive',
              },
            },
            {
              // Missing CID (0 -> null in History.fromJson) falls back to page=2
              'title': '多P视频',
              'view_at': 1700000150,
              'progress': 24,
              'history': {
                'oid': 117370450346417,
                'bvid': 'BV1wha26nExs',
                'cid': 0,
                'page': 2,
                'business': 'archive',
              },
            },
          ],
        }),
        HistoryData.fromJson({
          'cursor': {'max': 0, 'view_at': 0, 'business': ''},
          'list': [
            {
              'title': '番剧第一话',
              'view_at': 1700000050,
              'progress': -1,
              'history': {
                'oid': 90001,
                'epid': 50001,
                'cid': 80001,
                'business': 'pgc',
              },
            },
          ],
        }),
      ];

      var pageIndex = 0;
      final res = await scanWatchHistoryPages<String>(
        targets: targets,
        fetchPage: (_) async => pages[pageIndex++],
      );

      expect(res.pages, 2);
      expect(res.rows, 3);
      expect(res.stop, ScanStop.end);
      expect(res.matches['single'], 37000);
      expect(res.matches['multi-p2'], 24000);
      expect(res.matches['pgc-ep1'], DownloadWatchProgress.completed);
      expect(res.matches.containsKey('multi-p1'), isFalse);
      expect(res.matchedByPage, contains('multi-p2'));
      expect(res.reasons['multi-p1'], contains('其他分 P'));
    });

    test('searchHistory matching rejects title-only false positives', () {
      const target = (
        entry: 'p1',
        aid: 117370450346417,
        bvid: 'BV1wha26nExs',
        cid: 42393274432,
        page: 1,
        totalTimeMilli: 1968000,
        episodeBusiness: null,
        episodeId: null,
      );
      final fakeSearchPage = HistoryData.fromJson({
        'list': [
          {
            'title': '相同标题但不同稿件',
            'progress': 120,
            'history': {
              'oid': 999999999,
              'bvid': 'BVdifferent',
              'cid': 888888888,
              'page': 1,
              'business': 'archive',
            },
          },
        ],
      });

      final res = matchHistoryItems<String>(
        targets: const [target],
        items: fakeSearchPage.list!,
      );
      expect(res.matches, isEmpty);
    });

    test('describeArchiveStatus explains 62012, -404, 62002 and 0', () {
      expect(describeArchiveStatus(0), contains('可公开访问'));
      expect(describeArchiveStatus(62012), contains('62012'));
      expect(describeArchiveStatus(-404), contains('-404'));
      expect(describeArchiveStatus(62002), contains('62002'));
      expect(describeArchiveStatus(null, '网络请求失败'), contains('网络请求失败'));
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

  group('watch progress backup and non-destructive merge', () {
    test('round-trips multi-part P1/P2 progress and preserves local keys', () async {
      const p1Key = 'account/42393274432/12345';
      const p2Key = 'account/42393275746/12345';
      await box.put(p1Key, 16000);
      await box.put(p2Key, 24000);

      final exported = WatchProgressBackup.encodeBox(
        box,
        exportedAt: DateTime.utc(2026, 12, 13, 16),
      );
      final parsed = WatchProgressBackup.decode(exported);
      expect(parsed, {p1Key: 16000, p2Key: 24000});

      // Simulate fresh install + one already-watched local video
      await box.clear();
      await box.put('account/99999/12345', 50000);
      await box.put(p2Key, 30000); // local is farther than backup

      final result = await WatchProgressBackup.mergeIntoBox(box, parsed);
      expect(result.added, 1); // p1 added
      expect(result.advanced, 0);
      expect(result.retained, 1); // p2 kept at 30000
      expect(result.unchanged, 0);
      expect(box.get(p1Key), 16000);
      expect(box.get(p2Key), 30000);
      expect(box.get('account/99999/12345'), 50000);
    });

    test('combineSnapshots merges two devices without clobbering either', () {
      final deviceA = {
        'account/42393274432/12345': 16000,
        'account/42393275746/12345': 10000,
      };
      final deviceB = {
        'account/42393275746/12345': DownloadWatchProgress.completed,
        'account/43732242403/12345': 37000,
      };
      final combined = WatchProgressBackup.combineSnapshots(deviceA, deviceB);
      expect(combined, {
        'account/42393274432/12345': 16000,
        'account/42393275746/12345': DownloadWatchProgress.completed,
        'account/43732242403/12345': 37000,
      });
    });

    test('rejects invalid schema, newer version, and bad keys before writing', () {
      expect(
        () => WatchProgressBackup.decode('not json'),
        throwsFormatException,
      );
      expect(
        () => WatchProgressBackup.decode(jsonEncode({'type': 'wrong'})),
        throwsFormatException,
      );
      expect(
        () => WatchProgressBackup.decode(
          jsonEncode({
            'type': WatchProgressBackup.backupType,
            'formatVersion': 99,
            'entries': <String, int>{},
          }),
        ),
        throwsFormatException,
      );
      expect(
        () => WatchProgressBackup.decode(
          jsonEncode({
            'type': WatchProgressBackup.backupType,
            'formatVersion': 1,
            'entries': {'bad/key': 1000},
          }),
        ),
        throwsFormatException,
      );
      expect(
        () => WatchProgressBackup.decode(
          jsonEncode({
            'type': WatchProgressBackup.backupType,
            'formatVersion': 1,
            'entries': {'account/123/456': 0},
          }),
        ),
        throwsFormatException,
      );
      expect(
        () => WatchProgressBackup.decode(
          jsonEncode({
            'type': WatchProgressBackup.backupType,
            'formatVersion': 1,
            'entries': {'account/123/456': -2},
          }),
        ),
        throwsFormatException,
      );
    });
  });
}
