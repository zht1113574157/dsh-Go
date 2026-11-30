// Older app versions could save the session-only Auto preset as the default
// for new chats (`permission.defaultPreset: auto`; #26 stopped offering it).
// DSH 0.2.1 resolves that default when its permission presets start, before
// Auto is registered, so the plugin fails on every launch: no
// `permissionPresets` service, and no settings write either (`settings/mutate`
// and the plugin-config bridge only edit active plugins). The on-device
// engine's settings layer is a file the app can reach, so the app takes the
// value out of it and restarts DSH, which then starts the presets with its own
// default. A remote host offers no method that could, and is left alone.

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:yaml/yaml.dart';

import '../runtime/runtime_state.dart';
import '../share_code/guest_fs.dart';
import 'engine_control.dart';

/// The main profile's settings layer, where DSH's settings forms write.
const mainProfilePatch = '${GuestFs.dshHome}/profiles/web/cordis.patch.yml';

/// Takes a stored Auto default out of the on-device engine's main profile and
/// restarts DSH so its permission presets load. Nothing to take out: nothing
/// happens, so this runs on every local connect and acts once.
Future<void> clearAutoDefaultPreset(ProviderContainer container) async {
  try {
    final file = (await container.read(guestFsProvider.future))?.file(mainProfilePatch);
    if (file == null || !file.existsSync()) return;
    final fixed = withoutAutoDefaultPreset(file.readAsStringSync());
    if (fixed == null) return;
    final tmp = File('${file.path}.dsh-go-tmp')..writeAsStringSync(fixed, flush: true);
    tmp.renameSync(file.path);
    debugPrint('Permissions: cleared the stored Auto default for new chats');
    // Safe mode runs its own profile; leaving it starts the fixed one.
    if (!container.read(localRuntimeProvider).status.inSafeMode) await EngineControl.restart(container);
  } catch (error) {
    // The next connect tries again.
    debugPrint('Permissions: could not clear the stored Auto default: $error');
  }
}

/// [patch] without `defaultPreset: auto` in its `permission` rows (the whole
/// `config` when that is all it holds), or null when there is none or it is
/// not laid out one field per line, as DSH writes it.
String? withoutAutoDefaultPreset(String patch) {
  final Object? rows;
  try {
    rows = loadYaml(patch);
  } on YamlException {
    return null;
  }
  if (rows is! YamlList) return null;
  final cuts = <(int, int)>[];
  for (final row in rows.nodes) {
    if (row is! YamlMap || row['id'] != 'permission' || row.containsKey('insert')) continue;
    final config = row.nodes['config'];
    if (config is! YamlMap || config['defaultPreset'] != 'auto') continue;
    final (owner, field) = config.length == 1 ? (row, 'config') : (config, 'defaultPreset');
    final key = owner.nodes.keys.cast<YamlNode>().firstWhere((k) => k.value == field).span.start.offset;
    final value = config.nodes['defaultPreset']!.span.end.offset;
    final start = patch.lastIndexOf('\n', key) + 1;
    final newline = patch.indexOf('\n', value);
    final end = newline < 0 ? patch.length : newline + 1;
    final rest = patch.substring(value, end).trim();
    if (patch.substring(start, key).trim().isNotEmpty || rest.isNotEmpty && !rest.startsWith('#')) return null;
    cuts.add((start, end));
  }
  if (cuts.isEmpty) return null;
  var out = patch;
  for (final (start, end) in cuts.reversed) {
    out = out.replaceRange(start, end, '');
  }
  return out;
}

/// The four route-level compat lines a custom-siliconflow route needs so
/// pi-ai sends the system prompt as `system`, not `developer`: SiliconFlow
/// rejects `developer` with 400 code 20015. The original app's profile
/// carries them; a fresh install does not.
const _siliconFlowCompat = <String, Object>{
  'supportsDeveloperRole': false,
  'supportsStore': false,
  'maxTokensField': 'max_tokens',
  'requiresReasoningContentOnAssistantMessages': true,
};

/// Adds the missing compat lines for custom-siliconflow to the on-device
/// engine's main profile, then restarts DSH so pi-ai picks them up. Nothing
/// missing: nothing happens, so this runs on every local connect and acts once.
Future<void> ensureSiliconFlowCompat(ProviderContainer container) async {
  try {
    final file = (await container.read(guestFsProvider.future))?.file(mainProfilePatch);
    if (file == null || !file.existsSync()) return;
    final fixed = withSiliconFlowCompat(file.readAsStringSync());
    if (fixed == null) return;
    final tmp = File('${file.path}.dsh-go-tmp')..writeAsStringSync(fixed, flush: true);
    tmp.renameSync(file.path);
    debugPrint('Providers: added the SiliconFlow compat lines to the main profile');
    // Safe mode runs its own profile; leaving it starts the fixed one.
    if (!container.read(localRuntimeProvider).status.inSafeMode) await EngineControl.restart(container);
  } catch (error) {
    // The next connect tries again.
    debugPrint('Providers: could not add the SiliconFlow compat lines: $error');
  }
}

/// [patch] with the missing compat lines for custom-siliconflow added (only
/// the missing ones; a key that is already there keeps its value), or null
/// when there is nothing to add, no such route, or the layout is not one
/// field per line, as DSH writes it.
String? withSiliconFlowCompat(String patch) {
  final Object? rows;
  try {
    rows = loadYaml(patch);
  } on YamlException {
    return null;
  }
  if (rows is! YamlList) return null;
  for (final row in rows.nodes) {
    if (row is! YamlMap || row['id'] != 'llm-pi-ai' || row.containsKey('insert')) continue;
    final config = row.nodes['config'];
    if (config is! YamlMap) return null;
    final providers = config.nodes['providers'];
    if (providers is! YamlMap) return null;
    final route = providers.nodes['custom-siliconflow'];
    if (route is! YamlMap) return null;
    final compat = route.nodes['compat'];
    if (compat != null && compat is! YamlMap) return null;
    final missing = <String, Object>{};
    for (final entry in _siliconFlowCompat.entries) {
      if (compat is YamlMap && compat.containsKey(entry.key)) continue;
      missing[entry.key] = entry.value;
    }
    if (missing.isEmpty) return null;
    if (compat is YamlMap) return _insertCompatKeys(patch, compat, missing);
    return _insertCompatBlock(patch, route, missing);
  }
  return null;
}

/// The key node named [key] in [map], or null. (package:collection's
/// firstWhereOrNull is not available to the app package.)
YamlNode? _keyNode(YamlMap map, String key) {
  for (final node in map.nodes.keys) {
    if (node.value == key) return node;
  }
  return null;
}

String _yamlScalar(Object value) => value is String ? value : value.toString();

/// Inserts [lines] right after the line holding the anchor key, or null
/// when that line is not one field per line. [keyOffset] is the anchor
/// key's first character; [afterOffset] is the offset just past the anchor's
/// content on that line (the value's end).
String? _insertAfterLine(String patch, int keyOffset, int afterOffset, List<String> lines) {
  final lineStart = patch.lastIndexOf('\n', keyOffset) + 1;
  if (patch.substring(lineStart, keyOffset).trim().isNotEmpty) return null;
  final newline = patch.indexOf('\n', afterOffset);
  final end = newline < 0 ? patch.length : newline + 1;
  final rest = patch.substring(afterOffset, end).trim();
  if (rest.isNotEmpty && !rest.startsWith('#')) return null;
  final insert = '${lines.join('\n')}\n';
  if (newline < 0) return patch.replaceRange(end, end, '\n$insert');
  return patch.replaceRange(end, end, insert);
}

/// Adds a whole `compat:` block after the route's `apiKeyEnv` line (the
/// same place the manual fix puts it), or null when there is no such line.
String? _insertCompatBlock(String patch, YamlMap route, Map<String, Object> missing) {
  final key = _keyNode(route, 'apiKeyEnv');
  if (key == null) return null;
  final value = route.nodes['apiKeyEnv'];
  if (value == null) return null;
  final indent = ' ' * (key.span.start.offset - (patch.lastIndexOf('\n', key.span.start.offset) + 1));
  final lines = <String>[
    '$indent compat:',
    for (final entry in missing.entries) '$indent  ${entry.key}: ${_yamlScalar(entry.value)}',
  ];
  return _insertAfterLine(patch, key.span.start.offset, value.span.end.offset, lines);
}

/// Adds the missing keys at the end of an existing `compat:` block.
String? _insertCompatKeys(String patch, YamlMap compat, Map<String, Object> missing) {
  final lastKey = compat.nodes.keys.last;
  final lastValue = compat.nodes[lastKey];
  if (lastValue == null) return null;
  final indent = ' ' * (lastKey.span.start.offset - (patch.lastIndexOf('\n', lastKey.span.start.offset) + 1));
  final lines = <String>[
    for (final entry in missing.entries) '$indent${entry.key}: ${_yamlScalar(entry.value)}',
  ];
  return _insertAfterLine(patch, lastKey.span.start.offset, lastValue.span.end.offset, lines);
}
