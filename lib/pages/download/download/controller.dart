import 'dart:async';

import 'package:PiliPlus/common/widgets/dialog/dialog.dart';
import 'package:PiliPlus/models_new/download/bili_download_entry_info.dart';
import 'package:PiliPlus/models_new/download/download_info.dart';
import 'package:PiliPlus/pages/common/multi_select/base.dart'
    show BaseMultiSelectMixin;
import 'package:PiliPlus/services/download/download_service.dart';
import 'package:PiliPlus/services/download/watch_progress_backup.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:collection/collection.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart' as ui;

class DownloadController extends GetxController
    with BaseMultiSelectMixin<DownloadSeasonInfo> {
  final _downloadService = Get.find<DownloadService>();
  final seasons = RxList<DownloadSeasonInfo>();
  final flag = RxInt(0);
  bool _syncingWatchProgress = false;

  String exportWatchProgressJson() =>
      WatchProgressBackup.encodeBox(GStorage.watchProgress);

  Future<WatchProgressMergeResult> importWatchProgressJson(
    Map<String, dynamic> raw,
  ) {
    final incoming = WatchProgressBackup.parseJsonObject(raw);
    return WatchProgressBackup.mergeIntoBox(GStorage.watchProgress, incoming);
  }

  Future<void> syncWatchProgress() async {
    if (_syncingWatchProgress) return;
    final account = Accounts.history;
    if (account is! LoginAccount) {
      SmartDialog.showToast('请先登录观看历史账号');
      return;
    }

    _syncingWatchProgress = true;
    SmartDialog.showLoading(msg: '正在同步观看进度');
    String message;
    List<UnmatchedWatchEntry> unmatchedEntries = const [];
    try {
      final result = await _downloadService.syncWatchProgress(account);
      unmatchedEntries = result.unmatchedEntries;
      final unchanged =
          result.total -
          result.updated -
          result.completed -
          result.retained -
          result.unmatched;
      message = result.total == 0
          ? (result.uploaded > 0
                ? '已补传云端 ${result.uploaded} 个播放进度'
                : '暂无已下载的视频')
          : '已缓存 ${result.total} 个'
                '${result.uploaded > 0 ? '，补传云端 ${result.uploaded} 个' : ''}\n'
                '更新进度 ${result.updated} 个，新增已看完 ${result.completed} 个\n'
                '保留本地 ${result.retained} 个，无变化 $unchanged 个\n'
                '本次未匹配 ${result.unmatched} 个\n'
                '${result.summary}';
    } on StateError catch (error) {
      message = error.message;
    } catch (_) {
      message = '同步观看进度失败，请稍后重试';
    } finally {
      await SmartDialog.dismiss(status: SmartStatus.loading);
      _syncingWatchProgress = false;
    }
    final context = Get.context;
    if (context == null || !context.mounted || isClosed) return;
    if (unmatchedEntries.isEmpty) {
      SmartDialog.showToast(message);
      return;
    }

    var statusNotes = <int, String>{};
    final recoveredEntries = Set<BiliDownloadEntryInfo>.identity();
    String? extraBanner;
    var busy = false;

    String buildDetailsText() {
      final sb = StringBuffer(message);
      if (extraBanner != null && extraBanner!.isNotEmpty) {
        sb
          ..writeln()
          ..writeln()
          ..write(extraBanner);
      }
      sb
        ..writeln()
        ..writeln()
        ..writeln('未匹配详情');
      for (final item in unmatchedEntries) {
        sb
          ..writeln()
          ..writeln(item.title)
          ..write('CID ${item.entry.cid} · ${item.reason}');
        if (item.reportHint != null) {
          sb
            ..writeln()
            ..write(item.reportHint);
        }
        if (recoveredEntries.contains(item.entry)) {
          sb
            ..writeln()
            ..write('补查结果：已通过历史搜索命中并合并');
        } else if (statusNotes[item.entry.avid] case final note?) {
          sb
            ..writeln()
            ..write('稿件状态：$note');
        }
        sb.writeln();
      }
      return sb.toString().trimRight();
    }

    await SmartDialog.show(
      builder: (ctx) => ui.StatefulBuilder(
        builder: (ctx, setState) {
          final remainingEntries = unmatchedEntries
              .where((item) => !recoveredEntries.contains(item.entry))
              .map((item) => item.entry)
              .toList();
          final hasArchiveRemaining = remainingEntries.any(
            (e) => e.ep == null && e.avid > 0,
          );

          return ui.AlertDialog(
            title: const ui.Text('观看进度同步结果'),
            content: ui.SizedBox(
              width: 420,
              child: ui.SingleChildScrollView(
                child: ui.Text(buildDetailsText()),
              ),
            ),
            actions: [
              if (hasArchiveRemaining)
                ui.TextButton(
                  onPressed: busy
                      ? null
                      : () async {
                          setState(() {
                            busy = true;
                            extraBanner = '正在按投稿去重检查未匹配稿件状态…';
                          });
                          try {
                            final notes = await _downloadService
                                .diagnoseArchiveStatuses(
                                  remainingEntries,
                                  account: account,
                                );
                            setState(() {
                              statusNotes = {...statusNotes, ...notes};
                              extraBanner = '已检查 ${notes.length} 个投稿的当前状态';
                            });
                          } catch (_) {
                            setState(() {
                              extraBanner = '检查稿件状态失败，请稍后重试';
                            });
                          } finally {
                            setState(() => busy = false);
                          }
                        },
                  child: const ui.Text('检查稿件状态'),
                ),
              if (remainingEntries.isNotEmpty)
                ui.TextButton(
                  onPressed: busy
                      ? null
                      : () async {
                          setState(() {
                            busy = true;
                            extraBanner = '正在按标题检索云端老历史…';
                          });
                          try {
                            final res = await _downloadService
                                .recoverUnmatchedFromHistorySearch(
                                  account,
                                  remainingEntries,
                                );
                            setState(() {
                              recoveredEntries.addAll(res.recoveredEntries);
                              extraBanner =
                                  '历史搜索 ${res.searched} 次：命中 ${res.matched} 个，'
                                  '更新进度 ${res.updated} 个，新增已看完 ${res.completed} 个，'
                                  '保留本地 ${res.retained} 个';
                            });
                          } on StateError catch (error) {
                            setState(() => extraBanner = error.message);
                          } catch (_) {
                            setState(() => extraBanner = '按标题补查老历史失败，请稍后重试');
                          } finally {
                            setState(() => busy = false);
                          }
                        },
                  child: const ui.Text('补查老历史'),
                ),
              ui.TextButton(
                onPressed: busy ? null : SmartDialog.dismiss,
                child: const ui.Text('关闭'),
              ),
            ],
          );
        },
      ),
    );
  }

  @override
  List<DownloadSeasonInfo> get list => seasons;
  @override
  RxList<DownloadSeasonInfo> get state => seasons;

  List<BiliDownloadEntryInfo> get episodes {
    final episodes = <BiliDownloadEntryInfo>[];
    for (final seaon in seasons) {
      for (final page in seaon.pages) {
        final items = page.entries..sort(downloadEntrySort);
        final completed = items.where((e) => e.isCompleted);
        episodes.addAllIf(completed.isNotEmpty, completed);
      }
    }
    return episodes;
  }

  @override
  void onInit() {
    super.onInit();
    _loadList();
    _downloadService.flagNotifier.add(_loadList);
    unawaited(_downloadService.autoSyncWatchProgress());
  }

  @override
  void onClose() {
    _downloadService.flagNotifier.remove(_loadList);
    super.onClose();
  }

  Future<void> _loadList() async {
    await _downloadService.waitForInitialization;
    if (isClosed) return;
    if (_downloadService.downloadList.isEmpty) {
      seasons.clear();
      flag.value++;
      return;
    }
    final list = <DownloadSeasonInfo>[];
    for (final entry in _downloadService.downloadList) {
      final pageId = entry.pageId;
      final seasonInfo = entry.seasonInfo;
      final season = seasonInfo != null
          ? list.firstWhereOrNull((e) => e.seasonInfo == seasonInfo)
          : list.firstWhereOrNull((e) => e.pageId == pageId);
      if (season != null) {
        final page = season.pages.firstWhereOrNull((e) => e.pageId == pageId);
        if (page != null) {
          final aSortKey = entry.sortKey;
          final bSortKey = page.sortKey;
          if (aSortKey < bSortKey) {
            page
              ..cover = entry.cover
              ..sortKey = aSortKey;
          }
          page.entries.add(entry);
        } else {
          season.pages.add(
            entry.toDownloadPageInfo(pageId, sortKey: seasonInfo!.index),
          );
        }
      } else {
        list.add(
          DownloadSeasonInfo(
            pageId: pageId,
            seasonInfo: seasonInfo,
            pages: [
              entry.toDownloadPageInfo(pageId, sortKey: seasonInfo?.index),
            ],
          ),
        );
      }
    }
    seasons.value = list;
    flag.value++;
  }

  @override
  void onRemove() {
    showConfirmDialog(
      context: Get.context!,
      title: const ui.Text('确定删除选中视频？'),
      onConfirm: () async {
        SmartDialog.showLoading();
        for (final season in allChecked) {
          for (final page in season.pages) {
            await _downloadService.deletePage(
              pageDirPath: page.dirPath,
              refresh: false,
            );
          }
        }
        _downloadService.flagNotifier.refresh();
        if (enableMultiSelect.value) {
          rxCount.value = 0;
          enableMultiSelect.value = false;
        }
        SmartDialog.dismiss();
      },
    );
  }
}
