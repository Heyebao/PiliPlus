import 'package:PiliPlus/models_new/history/list.dart';
import 'package:PiliPlus/models_new/history/tab.dart';

typedef HistoryCursor = ({int max, int viewAt, String? business});

class HistoryData {
  List<HistoryTab>? tab;
  List<HistoryItemModel>? list;
  final HistoryCursor? cursor;

  HistoryData({this.tab, this.list, this.cursor});

  factory HistoryData.fromJson(Map<String, dynamic> json) => HistoryData(
    cursor: switch (json['cursor']) {
      final Map<String, dynamic> cursor
          when cursor['max'] is int && cursor['view_at'] is int =>
        (
          max: cursor['max'] as int,
          viewAt: cursor['view_at'] as int,
          business: switch (cursor['business']) {
            final String business when business.isNotEmpty => business,
            _ => null,
          },
        ),
      _ => null,
    },
    tab: (json['tab'] as List<dynamic>?)
        ?.map((e) => HistoryTab.fromJson(e as Map<String, dynamic>))
        .toList(),
    list: (json['list'] as List<dynamic>?)
        ?.map((e) => HistoryItemModel.fromJson(e as Map<String, dynamic>))
        .toList(),
  );
}
