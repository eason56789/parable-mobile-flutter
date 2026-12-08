// 使用统计（设置 → 数据与统计）。
//
// Parable 把每轮的 token / 时长 / 成本记进用量日志，按 all / 7d / 30d 聚合后
// 从 `GET /api/usage` 给出。手机端做的是**展示**：字段原样来自
// `crates/harness/src/usage.rs::build_snapshot`，不在这里重新计算——统计口径
// 只能有一个，否则手机和电脑会各说各话。

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/connection_state.dart' show activeConnectionProvider;
import '../common/segmented_pill.dart';
import '../shell/page_frame.dart';
import '../theme/theme.dart';
import 'settings_widgets.dart';

/// The ranges Parable aggregates by; `all` is the default.
const usageRanges = <String, String>{'all': '全部', '30d': '近 30 天', '7d': '近 7 天'};

/// The host's usage snapshot for [range], by range key.
final usageSnapshotProvider = FutureProvider.family<Map<String, Object?>, String>((ref, range) async {
  final client = ref.watch(activeConnectionProvider).value?.client;
  if (client == null) return const {};
  final json = await client.rpc.call('usage/get', {
    'request': {'range': range},
  });
  return json is Map ? Map<String, Object?>.from(json) : const {};
});

class UsageStatsPage extends ConsumerStatefulWidget {
  const UsageStatsPage({super.key});

  @override
  ConsumerState<UsageStatsPage> createState() => _UsageStatsPageState();
}

class _UsageStatsPageState extends ConsumerState<UsageStatsPage> {
  String _range = 'all';

  @override
  Widget build(BuildContext context) {
    final snap = ref.watch(usageSnapshotProvider(_range));
    return AppPage.list(
      title: '使用统计',
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: SegmentedPill<String>(
            segments: [for (final entry in usageRanges.entries) PillSegment(entry.key, entry.value)],
            selected: _range,
            onChanged: (v) => setState(() => _range = v),
          ),
        ),
        ...switch (snap) {
          AsyncData(:final value) when value.isEmpty => [
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 40),
              child: Center(child: Text('这台主机没有用量记录')),
            ),
          ],
          AsyncData(:final value) => _body(context, value),
          AsyncError(:final error) => [Padding(padding: const EdgeInsets.all(16), child: Text('$error'))],
          _ => const [Padding(padding: EdgeInsets.symmetric(vertical: 40), child: Center(child: CircularProgressIndicator()))],
        },
      ],
    );
  }

  List<Widget> _body(BuildContext context, Map<String, Object?> snap) {
    final summary = snap['summary'] is Map ? snap['summary'] as Map : const {};
    int num_(String key) => summary[key] is num ? (summary[key] as num).toInt() : 0;
    String fmtTokens(int n) => n >= 10000 ? '${(n / 1000).toStringAsFixed(1)}k' : '$n';
    return [
      SettingsSection(
        title: '总计',
        children: [
          InfoRow(label: 'Token', value: fmtTokens(num_('totalTokens'))),
          InfoRow(label: '输入 / 输出', value: '${fmtTokens(num_('inputTokens'))} / ${fmtTokens(num_('outputTokens'))}'),
          InfoRow(label: '会话', value: '${num_('totalSessions')}'),
          InfoRow(label: '轮次', value: '${num_('totalTurns')}'),
          InfoRow(label: '活跃天数', value: '${num_('activeDays')}'),
          InfoRow(label: '连续天数', value: '${num_('currentStreakDays')}（最长 ${num_('longestStreakDays')}）'),
        ],
      ),
      if (num_('estimatedCostUsd') > 0 || summary['favoriteModel'] != null)
        SettingsSection(
          title: '模型与成本',
          children: [
            if (summary['favoriteModel'] case final String model when model.isNotEmpty)
              InfoRow(label: '常用模型', value: model),
            if (num_('estimatedCostUsd') > 0)
              InfoRow(label: '估算成本', value: '\$${(summary['estimatedCostUsd'] as num).toStringAsFixed(2)}'),
          ],
        ),
      if (snap['topSessions'] case final List sessions when sessions.isNotEmpty)
        SettingsSection(
          title: '消耗最多的会话',
          children: [
            for (final raw in sessions.take(8))
              if (raw is Map)
                ListTile(
                  dense: true,
                  title: Text(
                    (raw['title'] is String && (raw['title'] as String).isNotEmpty)
                        ? raw['title'] as String
                        : (raw['sessionId'] as String? ?? ''),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: Text(
                    fmtTokens(raw['totalTokens'] is num ? (raw['totalTokens'] as num).toInt() : 0),
                    style: AppType.tabular(Theme.of(context).textTheme.bodyMedium!),
                  ),
                ),
          ],
        ),
    ];
  }
}
