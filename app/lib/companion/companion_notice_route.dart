import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/models_state.dart';
import '../state/provider_keys.dart';
import '../state/providers_state.dart';
import 'companion_state.dart';
import 'companion_test_log.dart';

/// Where the light client sends its model requests: a configured custom
/// provider, spoken in the protocol that provider is configured for, with
/// the key the app already keeps for that provider.
///
/// The light client follows the main conversation's custom model: the same
/// provider, the same model, the same protocol. The selection is read in
/// order: the pending model pick, then the companion main conversation's
/// stored model; when neither names a usable provider, the first qualifying
/// provider wins (OpenAI preferred, Anthropic next). A provider whose
/// configured protocol is OpenAI Responses is never selected: the light
/// client only speaks Chat Completions and Anthropic Messages, so a
/// Responses provider falls back to the DeepSeek default. The DeepSeek
/// settings key and the hardcoded endpoint/model stay the fallback:
/// [resolveCompanionNoticeRoute] returns null when no custom provider
/// qualifies, and the callers then use the DeepSeek default exactly as before.
class CompanionNoticeRoute {
  const CompanionNoticeRoute({
    required this.provider,
    required this.protocol,
    required this.endpoint,
    required this.model,
    required this.key,
    this.headers = const {},
  });

  /// Usage-accounting label, e.g. 'custom-siliconflow'.
  final String provider;

  /// 'openai' or 'anthropic': which wire the triage speaks to [endpoint].
  final String protocol;

  /// '<baseUrl>/chat/completions' (OpenAI) or '<baseUrl>/v1/messages'
  /// (Anthropic, the standard endpoint after [normalizeBaseUrl]).
  final String endpoint;

  /// The model id to request on this provider.
  final String model;

  /// The provider's key from the local vault.
  final String key;

  /// Extra request headers from the provider (tenant id, custom auth, ...).
  /// Merged into the light client's requests after the standard headers.
  final Map<String, String> headers;
}

/// Route resolution runs on every refresh, so identical outcome lines
/// would flood the log (six identical "route 已选" lines in seven
/// seconds). Log a route line only when its exact text changes; a changed
/// route, a new skip reason, or a new failure still logs.
String? _lastRouteMessage;

@visibleForTesting
void resetRouteLogDedupForTest() {
  _lastRouteMessage = null;
}

void _recordRouteOnce(String message) {
  if (message == _lastRouteMessage) return;
  _lastRouteMessage = message;
  companionTestLog.record(CompanionTestLogKind.route, message);
}

/// Resolves the triage route from the configured custom providers, or null.
///
/// A provider qualifies when it has a stored key in the local vault
/// ([ProviderKeyVault], Android Keystore, `provider_key_<id>`), at least one
/// model, and a protocol the light client speaks (OpenAI Chat Completions
/// or Anthropic Messages; Responses is excluded). When the engine's
/// credential store explicitly says the provider's key is not configured,
/// the vault copy may be stale and the provider is skipped. Never throws:
/// every failure degrades to null (DeepSeek fallback). A provider created
/// on a remote host has no local vault copy and is skipped.
///
/// Fallback chain when no current selection matches: first qualifying
/// provider (OpenAI preferred, Anthropic next, else first), first model.
/// When that also fails, null (DeepSeek default). The last valid route is
/// NOT kept: a provider that disappears must not keep receiving requests.
Future<CompanionNoticeRoute?> resolveCompanionNoticeRoute(Ref ref) async {
  try {
    final snapshot = await ref.read(customProvidersProvider.future);
    if (snapshot == null) {
      _recordRouteOnce('route 未选：无渠道快照，走 DeepSeek 默认');
      return null;
    }
    final keys = await ref.read(providerKeyVaultProvider).readAll();
    if (keys.isEmpty) {
      _recordRouteOnce('route 未选：vault 里没有 key，走 DeepSeek 默认');
      return null;
    }
    final candidates = <CustomProvider>[];
    for (final provider in snapshot.providers) {
      final key = keys[provider.id]?.trim();
      if (key == null || key.isEmpty) {
        _recordRouteOnce('route 跳过渠道 ${provider.id}：vault 里没 key');
        continue;
      }
      if (provider.models.isEmpty) {
        _recordRouteOnce('route 跳过渠道 ${provider.id}：没有可用模型');
        continue;
      }
      // The light client only speaks Chat Completions and Anthropic
      // Messages; a Responses-configured provider cannot be served.
      if (provider.api == ProviderApi.openaiResponses) {
        _recordRouteOnce('route 跳过渠道 ${provider.id}：Responses 协议不走分流');
        continue;
      }
      // The engine explicitly saying "not configured" means the vault
      // copy may be stale (provider deleted on the engine). A missing
      // credential entry does not block: the vault key is the value the
      // light client actually sends.
      final env = provider.apiKeyEnv;
      if (env != null && env.isNotEmpty && snapshot.credentials[env]?.configured == false) {
        _recordRouteOnce('route 跳过渠道 ${provider.id}：引擎说 key 未配置');
        continue;
      }
      candidates.add(provider);
    }
    if (candidates.isEmpty) {
      _recordRouteOnce('route 未选：无合格渠道，走 DeepSeek 默认');
      return null;
    }
    // Follow the current selection when it names a usable provider.
    final selection = _currentSelection(ref);
    if (selection != null) {
      for (final provider in candidates) {
        if (provider.id != selection.provider) continue;
        if (!provider.models.any((m) => m.id == selection.model)) continue;
        final route = _buildRoute(provider, selection.model, keys[provider.id]!.trim());
        _recordRouteOnce(
          route == null
              ? 'route 未选：${provider.id} baseUrl 为空，走 DeepSeek 默认'
              : 'route 已选：${route.provider}/${route.model}（${route.protocol}），来自当前选择',
        );
        return route;
      }
      // The selection names no usable provider; fall through to the
      // first-qualifying fallback below.
    }
    bool isOpenAi(CustomProvider p) => p.api == ProviderApi.openaiCompletions;
    bool isAnthropic(CustomProvider p) => p.api == ProviderApi.anthropicMessages;
    final provider = candidates.firstWhere(
      isOpenAi,
      orElse: () => candidates.firstWhere(isAnthropic, orElse: () => candidates.first),
    );
    final route = _buildRoute(provider, provider.models.first.id, keys[provider.id]!.trim());
    _recordRouteOnce(
      route == null
          ? 'route 未选：${provider.id} baseUrl 为空，走 DeepSeek 默认'
          : 'route 已选：${route.provider}/${route.model}（${route.protocol}），回落首个合格渠道',
    );
    return route;
  } on Object {
    return null;
  }
}

CompanionNoticeRoute? _buildRoute(CustomProvider provider, String model, String key) {
  final protocol = provider.api == ProviderApi.anthropicMessages ? 'anthropic' : 'openai';
  // Normalize first: a baseUrl that already ends with the request path
  // (or with /v1) must not get the path appended a second time.
  final base = normalizeBaseUrl(provider.baseUrl, provider.api ?? ProviderApi.openaiCompletions);
  if (base.isEmpty) return null;
  return CompanionNoticeRoute(
    provider: provider.id,
    protocol: protocol,
    endpoint: protocol == 'openai' ? '$base/chat/completions' : '$base/v1/messages',
    model: model,
    key: key,
    headers: Map<String, String>.unmodifiable(provider.headers),
  );
}

/// The model the main conversation is currently using, if one is known:
/// the pending pick from the new-chat screen, else the companion main
/// conversation's stored model. Null when neither is set.
ModelSelection? _currentSelection(Ref ref) {
  final pending = ref.read(pendingModelProvider);
  if (pending != null) return pending;
  final sessionId = ref.read(companionChatIdProvider);
  if (sessionId == null) return null;
  final bindings = ref.read(companionSessionsProvider);
  for (final binding in bindings.values) {
    if (binding.sessionId == sessionId) return binding.model;
  }
  return null;
}

/// The custom-provider route the host resolved, shared by the whole light
/// client (triage, light-mode conversation, memory extraction). Null until
/// the host resolves it, or when no custom provider qualifies (then the
/// Light default — official DeepSeek + settings key — applies). The host
/// re-resolves it when the provider list or the selected model changes;
/// the light transports read it at call time, so a route resolved after a
/// call started does not affect that call.
class CompanionNoticeRouteNotifier extends Notifier<CompanionNoticeRoute?> {
  @override
  CompanionNoticeRoute? build() => null;

  void set(CompanionNoticeRoute? route) => state = route;
}

final companionNoticeRouteProvider =
    NotifierProvider<CompanionNoticeRouteNotifier, CompanionNoticeRoute?>(CompanionNoticeRouteNotifier.new);
