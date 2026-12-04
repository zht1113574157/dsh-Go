// Both room modes edit the same phone-owned memory store. A dialog keeps its
// card/source revision; a stale save refreshes instead of overwriting a change.
import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../companion/companion_memory.dart';
import '../../companion/companion_memory_id.dart';
import '../../companion/companion_memory_worker.dart' show CompanionMemoryWork;
import '../../companion/companion_shared_context.dart';
import '../../companion/companion_widget.dart';
import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../common/app_dialog.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../common/empty_view.dart';
import '../settings/settings_widgets.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/semantic_colors.dart';

const _maxLength = 512;

/// 记得事页的屏幕记忆筛选：全部 / 只看屏幕记忆 / 隐藏屏幕记忆。
enum _ScreenFilter { all, only, hide }

class CompanionMemoryPage extends ConsumerStatefulWidget {
  const CompanionMemoryPage({super.key, required this.memory, this.characterId});

  final CompanionMemoryOwner memory;
  // A captured character, not a selector for all roles. Null means shared only.
  final String? characterId;

  @override
  ConsumerState<CompanionMemoryPage> createState() => _CompanionMemoryPageState();
}

class _CompanionMemoryPageState extends ConsumerState<CompanionMemoryPage> {
  bool _busy = false;

  /// 从通知看到的: only her notes from notifications, with where each came from.
  bool _fromNotices = false;

  /// 屏幕记忆筛选，默认全部显示。
  _ScreenFilter _screenFilter = _ScreenFilter.all;

  /// 用户手动展开 / 折叠过的屏幕分组。默认只展开今天的分组。
  final Set<String> _expandedScreenGroups = {};
  final Set<String> _collapsedScreenGroups = {};
  /// Why she can't save new memories on her own right now; null while she can.
  String? _paused;

  /// While she can't, the probe runs again now and then: a key or model fixed
  /// elsewhere (settings, the host) has no signal here. It reads live state only.
  Timer? _recheck;

  @override
  void initState() {
    super.initState();
    widget.memory.addListener(_changed);
    widget.memory.maintenanceWork.addListener(_checkAgain);
    unawaited(_clearWidget());
    unawaited(_checkReadiness());
  }

  // A finished or stopped attempt may come from a route that changed meanwhile.
  void _checkAgain() => unawaited(_checkReadiness());

  Future<void> _checkReadiness() async {
    final readiness = await widget.memory.maintenanceReadiness();
    if (!mounted) return;
    setState(() => _paused = readiness.available ? null : readiness.reason);
    if (_paused == null) {
      _recheck?.cancel();
      _recheck = null;
    } else {
      _recheck ??= Timer.periodic(const Duration(seconds: 3), (_) => _checkAgain());
    }
  }

  @override
  void didUpdateWidget(CompanionMemoryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.memory, widget.memory)) {
      oldWidget.memory.removeListener(_changed);
      oldWidget.memory.maintenanceWork.removeListener(_checkAgain);
      widget.memory.addListener(_changed);
      widget.memory.maintenanceWork.addListener(_checkAgain);
    }
  }

  @override
  void dispose() {
    widget.memory.removeListener(_changed);
    widget.memory.maintenanceWork.removeListener(_checkAgain);
    _recheck?.cancel();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _clearWidget() async {
    final done = await widget.memory.clearWidget(ref.read(companionWidgetProvider));
    if (!done && mounted) showBriefNotice(context, context.l10n.companionMemoryWidgetPending);
  }

  Future<void> _write(void Function(CompanionMemoryStore) change) async {
    if (!mounted || _busy) return;
    setState(() => _busy = true);
    try {
      change(widget.memory.store);
      widget.memory.changed();
      await _clearWidget();
    } on Object catch (error) {
      if (!mounted) return;
      final conflict = error is DshRemoteException && error.code.endsWith('conflict');
      showBriefNotice(
        context,
        conflict ? context.l10n.companionMemoryConflict : context.l10n.companionMemorySaveFailed,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<String?> _editor(String title, String initial, {required int maxLength}) async {
    var input = initial;
    String? tooLong;
    return showAppDialog<String>(
      context: context,
      builder: (dialog) => StatefulBuilder(
        builder: (dialog, setDialog) => AlertDialog(
          title: Text(title),
          content: TextFormField(
            initialValue: input,
            onChanged: (value) {
              input = value;
              if (tooLong != null) setDialog(() => tooLong = null);
            },
            autofocus: true,
            minLines: 2,
            maxLines: 6,
            maxLength: maxLength,
            maxLengthEnforcement: MaxLengthEnforcement.none,
            decoration: InputDecoration(hintText: context.l10n.companionMemoryHint, errorText: tooLong),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog), child: Text(dialog.l10n.commonCancel)),
            FilledButton(
              onPressed: () {
                if (input.runes.length > maxLength) {
                  setDialog(() => tooLong = dialog.l10n.engineFieldMaxCharacters(maxLength));
                } else if (input.trim().isNotEmpty) {
                  Navigator.pop(dialog, input);
                }
              },
              child: Text(dialog.l10n.companionMemorySave),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _edit([MemoryRow? row]) async {
    final memory = widget.memory;
    final initial = row?['text'] as String? ?? '';
    final text = await _editor(context.l10n.companionMemoryEdit, initial, maxLength: _maxLength);
    if (!mounted || !identical(memory, widget.memory) || text == null || text == initial) return;
    final changedValue = normalizeMemoryText(text) != normalizeMemoryText(initial);
    await _write(
      (store) => store.saveManual(
        CompanionMemory(
          id: row?['id'] as String? ?? companionMemoryId(),
          text: text,
          kind: row?['kind'] as String? ?? 'fact',
          keywords: (row?['keywords'] as List<String>?) ?? const [],
          pinned: row?['pinned'] == true,
          expiresAt: row?['expires_at_ms'] == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(row!['expires_at_ms']! as int, isUtc: true),
        ),
        expectedRowRev: row?['row_rev'] as int?,
        currentValueChange: changedValue,
        realityKnown: changedValue || row?['eligible'] == true,
      ),
    );
  }

  Future<void> _delete(MemoryRow row) async {
    final memory = widget.memory;
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(dialog.l10n.companionMemoryForgetTitle),
        content: Text(row['text']! as String),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(dialog.l10n.commonCancel)),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: DshColors.of(dialog).danger,
              foregroundColor: DshColors.of(dialog).onDanger,
            ),
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(dialog.l10n.companionMemoryForget),
          ),
        ],
      ),
    );
    if (!mounted || !identical(memory, widget.memory) || ok != true) return;
    Feel.thud();
    await _write((store) => store.deleteCard(id: row['id']! as String, expectedRowRev: row['row_rev']! as int));
  }

  Future<void> _clearNotices() async {
    final memory = widget.memory;
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(dialog.l10n.companionMemoryNoticesClearTitle),
        content: Text(dialog.l10n.companionMemoryNoticesClearBody),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(dialog.l10n.commonCancel)),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: DshColors.of(dialog).danger,
              foregroundColor: DshColors.of(dialog).onDanger,
            ),
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(dialog.l10n.companionMemoryNoticesClear),
          ),
        ],
      ),
    );
    if (!mounted || !identical(memory, widget.memory) || ok != true) return;
    Feel.thud();
    await _write((store) => store.clearNoticeMemories());
  }

  /// 微信 · 11月23日 14:05 for a note from a notification; null for any other card.
  String? _noticeSource(MemoryRow row) {
    if (row['source'] case {'kind': 'notice', 'app': final String app, 'observed_at_ms': final int at}) {
      final local = DateTime.fromMillisecondsSinceEpoch(at).toLocal();
      final material = MaterialLocalizations.of(context);
      final time = material.formatTimeOfDay(
        TimeOfDay.fromDateTime(local),
        alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
      );
      return '$app · ${material.formatShortMonthDay(local)} $time';
    }
    return null;
  }

  /// The store attaches a source map to every recent card; screen cards
  /// carry kind 'screen' with their package, scene and observed time.
  Map<String, Object?>? _screenSource(MemoryRow row) {
    final source = row['source'];
    if (source is Map && source['kind'] == 'screen') return Map<String, Object?>.from(source);
    return null;
  }

  bool _isScreenRow(MemoryRow row) => _screenSource(row) != null;

  /// 微信 · 聊天 · 11月29日 14:05 for a screen note.
  String _screenSubtitle(Map<String, Object?> source) {
    final at = DateTime.fromMillisecondsSinceEpoch(source['observed_at_ms'] as int).toLocal();
    final material = MaterialLocalizations.of(context);
    final time = material.formatTimeOfDay(
      TimeOfDay.fromDateTime(at),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );
    final scene = source['scene'] as String? ?? '';
    final parts = <String>[
      screenAppDisplayName(source['package'] as String),
      if (scene.isNotEmpty) screenSceneLabel(scene),
      '${material.formatShortMonthDay(at)} $time',
    ];
    return parts.join(' · ');
  }

  String _screenGroupKey(MemoryRow row) {
    final source = _screenSource(row)!;
    final at = DateTime.fromMillisecondsSinceEpoch(source['observed_at_ms'] as int).toLocal();
    return "${source['package']}|${at.year}-${at.month}-${at.day}";
  }

  /// "微信 · 今天" / "微信 · 11月28日".
  String _screenGroupTitle(MemoryRow row) {
    final source = _screenSource(row)!;
    final at = DateTime.fromMillisecondsSinceEpoch(source['observed_at_ms'] as int).toLocal();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(at.year, at.month, at.day);
    final label = day == today
        ? '今天'
        : day == today.subtract(const Duration(days: 1))
            ? '昨天'
            : MaterialLocalizations.of(context).formatShortMonthDay(at);
    return '${screenAppDisplayName(source['package'] as String)} · $label';
  }

  DateTime _screenGroupDate(MemoryRow row) {
    final source = _screenSource(row)!;
    final at = DateTime.fromMillisecondsSinceEpoch(source['observed_at_ms'] as int).toLocal();
    return DateTime(at.year, at.month, at.day);
  }

  bool _screenGroupExpanded(_ScreenGroup group) {
    if (_expandedScreenGroups.contains(group.key)) return true;
    if (_collapsedScreenGroups.contains(group.key)) return false;
    final now = DateTime.now();
    return group.date == DateTime(now.year, now.month, now.day);
  }

  void _toggleScreenGroup(_ScreenGroup group) {
    setState(() {
      if (_screenGroupExpanded(group)) {
        _collapsedScreenGroups.add(group.key);
        _expandedScreenGroups.remove(group.key);
      } else {
        _expandedScreenGroups.add(group.key);
        _collapsedScreenGroups.remove(group.key);
      }
    });
  }

  /// Screen text is hers to read in full and to forget, not to rewrite.
  Future<void> _showScreenDetail(MemoryRow row) async {
    final source = _screenSource(row);
    await showAppDialog<void>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(screenTitle(row['text']! as String)),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (source != null)
                Text(
                  _screenSubtitle(source),
                  style: Theme.of(dialog).textTheme.bodySmall?.copyWith(
                    color: DshColors.of(dialog).textTertiary,
                  ),
                ),
              const SizedBox(height: 8),
              Text(row['text']! as String),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            // 硬编码中文：测试日志页同款做法，避免为这一个新串走 l10n 再生成。
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Widget _screenBadge() {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        border: Border.all(color: scheme.outline),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text('屏幕', style: TextStyle(fontSize: 11, color: scheme.secondary)),
    );
  }

  Widget _screenTile(MemoryRow row) {
    final source = _screenSource(row)!;
    return SettingsTile(
      icon: AppIcons.readScreen,
      tinted: false,
      title: screenTitle(row['text']! as String),
      titleMaxLines: 1,
      subtitle: _screenSubtitle(source),
      onTap: () => unawaited(_showScreenDetail(row)),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _screenBadge(),
          PopupMenuButton<String>(
            enabled: !_busy,
            tooltip: context.l10n.companionMemoryActions,
            onSelected: (action) => unawaited(_action(action, row)),
            itemBuilder: (_) => [PopupMenuItem(value: 'forget', child: Text(context.l10n.companionMemoryForget))],
          ),
        ],
      ),
    );
  }

  Widget _screenGroupHeader(_ScreenGroup group) {
    final expanded = _screenGroupExpanded(group);
    return SettingsTile(
      icon: AppIcons.readScreen,
      tinted: false,
      title: group.title,
      subtitle: '${group.rows.length} 条屏幕记忆',
      onTap: () => _toggleScreenGroup(group),
      trailing: Icon(expanded ? Icons.expand_less : Icons.expand_more),
    );
  }

  Widget _tileForRow(MemoryRow row) {
    if (_isScreenRow(row)) return _screenTile(row);
    if (_noticeSource(row) case final source?) {
      // What she saw in a notification is hers to forget, not to rewrite.
      return SettingsTile(
        icon: AppIcons.mail,
        tinted: false,
        title: row['text']! as String,
        subtitle: source,
        trailing: PopupMenuButton<String>(
          enabled: !_busy,
          tooltip: context.l10n.companionMemoryActions,
          onSelected: (action) => unawaited(_action(action, row)),
          itemBuilder: (_) => [PopupMenuItem(value: 'forget', child: Text(context.l10n.companionMemoryForget))],
        ),
      );
    }
    return SettingsTile(
      icon: AppIcons.bookmark,
      tinted: false,
      title: row['text']! as String,
      subtitle: switch (row['layer']) {
        'diary' => '${context.l10n.companionMemoryDiary} · ${row['local_day']}',
        'impression' => context.l10n.companionMemoryImpression,
        _ => row['collection'] == 'person' ? context.l10n.companionMemoryPerson : context.l10n.companionMemoryCard,
      },
      onTap: _busy ? null : () => _edit(row),
      trailing: PopupMenuButton<String>(
        enabled: !_busy,
        tooltip: context.l10n.companionMemoryActions,
        onSelected: (action) => unawaited(_action(action, row)),
        itemBuilder: (_) => [
          PopupMenuItem(value: 'edit', child: Text(context.l10n.companionMemoryEdit)),
          PopupMenuItem(value: 'forget', child: Text(context.l10n.companionMemoryForget)),
        ],
      ),
    );
  }

  /// Screen rows fold into one collapsible section per app + local day; the
  /// section sits at its first member in the page's existing card order.
  /// Every other row renders exactly as before.
  List<Widget> _listChildren(List<MemoryRow> cards) {
    final blocks = <Object>[];
    final groupAt = <String, int>{};
    for (final row in cards) {
      if (!_isScreenRow(row)) {
        blocks.add(row);
        continue;
      }
      final key = _screenGroupKey(row);
      final at = groupAt[key];
      if (at == null) {
        groupAt[key] = blocks.length;
        blocks.add(
          _ScreenGroup(key: key, title: _screenGroupTitle(row), date: _screenGroupDate(row), rows: [row]),
        );
      } else {
        (blocks[at] as _ScreenGroup).rows.add(row);
      }
    }
    return [
      for (final block in blocks)
        if (block is MemoryRow)
          _tileForRow(block)
        else if (block is _ScreenGroup) ...[
          _screenGroupHeader(block),
          if (_screenGroupExpanded(block)) for (final row in block.rows) _screenTile(row),
        ],
    ];
  }

  Future<void> _action(String action, MemoryRow row) async {
    if (_busy) return;
    if (action == 'edit') return _edit(row);
    if (action == 'forget') return _delete(row);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final notices = widget.memory.store.noticeMemories();
    // The filter goes with the last note: clearing them returns to all of her memory.
    final fromNotices = _fromNotices && notices.isNotEmpty;
    final allCards = fromNotices ? notices : widget.memory.store.memoryPageCards(characterId: widget.characterId);
    final hasScreenRows = allCards.any(_isScreenRow);
    final cards = switch (_screenFilter) {
      _ScreenFilter.only => [for (final row in allCards) if (_isScreenRow(row)) row],
      _ScreenFilter.hide => [for (final row in allCards) if (!_isScreenRow(row)) row],
      _ScreenFilter.all => allCards,
    };
    final Widget list = cards.isEmpty
        ? EmptyView(
            icon: AppIcons.bookmark,
            title: l10n.companionMemoryEmpty,
            message: l10n.companionMemoryEmptyHint,
            onAction: _busy ? null : _edit,
            actionLabel: l10n.companionMemoryAdd,
          )
        : SheetGroup(
            margin: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            children: _listChildren(cards),
          );
    final status = switch (_paused) {
      'phone_key_required' => l10n.companionMemoryPausedKey,
      'model_unconfigured' => l10n.companionMemoryPausedModel,
      'memory_tools_unavailable' || 'agent_unsupported' => l10n.companionMemoryPausedTools,
      final String reason when reason.startsWith('host/') => l10n.companionMemoryPausedHost,
      _ => null,
    };
    final Widget? banner = status != null
        ? SheetGroup(
            margin: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            children: [
              SettingsTile(icon: AppIcons.info, tinted: false, title: l10n.companionMemoryPaused, subtitle: status),
            ],
          )
        : const {CompanionMemoryWork.waiting, CompanionMemoryWork.configuration}.contains(widget.memory.lastMaintenanceWork)
        ? Padding(
            padding: const EdgeInsets.fromLTRB(24, 4, 24, 8),
            child: Text(
              l10n.companionMemoryWaiting,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
            ),
          )
        : null;
    final Widget body = notices.isEmpty && banner == null
        ? list
        : notices.isEmpty
        ? Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [banner!, list])
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ?banner,
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: SegmentedPill<bool>(
                  key: const ValueKey('memory-filter'),
                  segments: [
                    PillSegment(false, l10n.companionMemoryAll),
                    PillSegment(true, l10n.companionMemoryFromNotices),
                  ],
                  selected: fromNotices,
                  onChanged: (value) => setState(() => _fromNotices = value),
                  expand: true,
                ),
              ),
              if (hasScreenRows)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: SegmentedPill<_ScreenFilter>(
                    key: const ValueKey('memory-screen-filter'),
                    segments: [
                      PillSegment(_ScreenFilter.all, l10n.companionMemoryAll),
                      // 硬编码中文：测试日志页同款做法，避免为这两个新串走 l10n 再生成。
                      const PillSegment(_ScreenFilter.only, '只看屏幕记忆'),
                      const PillSegment(_ScreenFilter.hide, '隐藏屏幕记忆'),
                    ],
                    selected: _screenFilter,
                    onChanged: (value) => setState(() => _screenFilter = value),
                    expand: true,
                  ),
                ),
              list,
              if (fromNotices)
                SheetGroup(
                  margin: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                  children: [
                    SettingsTile(
                      tinted: false,
                      danger: true,
                      title: l10n.companionMemoryNoticesClear,
                      onTap: _busy ? null : () => unawaited(_clearNotices()),
                    ),
                  ],
                ),
            ],
          );
    return AppPage(
      title: l10n.companionMemoryTitle,
      subtitle: Text(
        l10n.companionMemoryScope(l10n.commonThisPhone),
        style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
      ),
      actions: [
        IconButton(tooltip: l10n.companionMemoryAdd, icon: const Icon(AppIcons.add), onPressed: _busy ? null : _edit),
      ],
      slivers: [SliverToBoxAdapter(child: body)],
    );
  }
}

/// One app + one local day of screen memories, rendered as a collapsible
/// section inside the flat list. The block sits at its first member in the
/// page's existing card order.
class _ScreenGroup {
  _ScreenGroup({required this.key, required this.title, required this.date, required this.rows});

  final String key;
  final String title;
  final DateTime date;
  final List<MemoryRow> rows;
}
