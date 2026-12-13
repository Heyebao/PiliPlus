import 'dart:async';

import 'package:PiliPlus/common/widgets/dialog/dialog.dart';
import 'package:PiliPlus/models_new/download/download_info.dart';
import 'package:PiliPlus/pages/common/multi_select/base.dart'
    show BaseMultiSelectMixin;
import 'package:PiliPlus/services/download/download_service.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:collection/collection.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart' show Text;
import 'package:flutter/material.dart' as ui;

class DownloadController extends GetxController
    with BaseMultiSelectMixin<DownloadSeasonInfo> {
  final _downloadService = Get.find<DownloadService>();
  final seasons = RxList<DownloadSeasonInfo>();
  final flag = RxInt(0);
  bool _syncingWatchProgress = false;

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
    List<String> details = const [];
    try {
      final result = await _downloadService.syncWatchProgress(account);
      details = result.details;
      final unchanged =
          result.total -
          result.updated -
          result.completed -
          result.retained -
          result.unmatched;
      message = result.total == 0
          ? '暂无已下载的视频'
          : '已缓存 ${result.total} 个\n'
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
    if (details.isEmpty) {
      SmartDialog.showToast(message);
      return;
    }
    await ui.showDialog<void>(
      context: context,
      builder: (ctx) => ui.AlertDialog(
        title: const ui.Text('观看进度同步结果'),
        content: ui.SizedBox(
          width: 420,
          child: ui.SingleChildScrollView(
            child: ui.SelectableText(
              '$message\n\n未匹配详情\n\n${details.join("\n\n")}',
            ),
          ),
        ),
        actions: [
          ui.TextButton(
            onPressed: () => ui.Navigator.of(ctx).pop(),
            child: const ui.Text('关闭'),
          ),
        ],
      ),
    );
  }

  @override
  List<DownloadSeasonInfo> get list => seasons;
  @override
  RxList<DownloadSeasonInfo> get state => seasons;

  @override
  void onInit() {
    super.onInit();
    _loadList();
    _downloadService.flagNotifier.add(_loadList);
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
      title: const Text('确定删除选中视频？'),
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
