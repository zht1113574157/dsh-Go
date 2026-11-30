// Test-log viewer for the personal-assistant rebuild. Lists the in-memory
// companion test log (newest first), filters by kind, exports it as a .txt
// file to share, and clears it. Test-only diagnostic page; reached from the
// "测试日志" entry in the personal-assistant section of the notices page.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../companion/companion_test_log.dart';

class CompanionTestLogPage extends StatefulWidget {
  const CompanionTestLogPage({super.key});

  @override
  State<CompanionTestLogPage> createState() => _CompanionTestLogPageState();
}

class _CompanionTestLogPageState extends State<CompanionTestLogPage> {
  CompanionTestLogKind? _filter; // null = all kinds.

  Future<void> _export() async {
    try {
      final dir = await getTemporaryDirectory();
      final name = 'dsh-go-test-log-${DateTime.now().millisecondsSinceEpoch}.txt';
      final file = File('${dir.path}/$name');
      await file.writeAsString(companionTestLog.exportText());
      await Share.shareXFiles([XFile(file.path)], text: 'DSH Go 伙伴测试日志');
    } on Object catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('导出失败：$error')),
      );
    }
  }

  Future<void> _clear() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清空测试日志'),
        content: const Text('清空后无法恢复，确定要清空吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok == true) companionTestLog.clear();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('测试日志'),
        actions: [
          IconButton(
            icon: const Icon(Icons.share),
            tooltip: '导出',
            onPressed: _export,
          ),
          IconButton(
            icon: const Icon(Icons.delete),
            tooltip: '清空',
            onPressed: _clear,
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: companionTestLog,
        builder: (context, _) {
          final entries = companionTestLog.entries.reversed.toList();
          final shown = _filter == null
              ? entries
              : entries.where((e) => e.kind == _filter).toList();
          return Column(
            children: [
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                child: Row(
                  children: [
                    _chip(context, null, '全部'),
                    for (final kind in CompanionTestLogKind.values)
                      _chip(context, kind, kind.label),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: shown.isEmpty
                    ? const Center(child: Text('暂无日志'))
                    : ListView.builder(
                        itemCount: shown.length,
                        itemBuilder: (context, index) {
                          final entry = shown[index];
                          final time = entry.at.toLocal().toIso8601String().substring(11, 19);
                          return ListTile(
                            dense: true,
                            title: Text(
                              entry.message,
                              style: Theme.of(context).textTheme.bodyMedium,
                            ),
                            subtitle: entry.detail == null
                                ? null
                                : Text(
                                    entry.detail!,
                                    style: Theme.of(context).textTheme.bodySmall,
                                  ),
                            leading: Text(
                              time,
                              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            ),
                            trailing: Text(
                              entry.kind.label,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          );
                        },
                      ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _chip(BuildContext context, CompanionTestLogKind? kind, String label) {
    final selected = _filter == kind;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: ChoiceChip(
        label: Text(label),
        selected: selected,
        onSelected: (_) => setState(() => _filter = kind),
      ),
    );
  }
}
