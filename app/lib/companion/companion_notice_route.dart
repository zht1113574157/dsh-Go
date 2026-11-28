import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/provider_keys.dart';
import '../state/providers_state.dart';

/// Where the notice triage sends its classification request: a configured
/// custom provider, spoken in the protocol that provider is configured for,
/// with the key the app already keeps for that provider.
///
/// The triage follows the main conversation's custom model: the same
/// provider, the same model, the same protocol. A provider whose configured
/// protocol is OpenAI is preferred (the main chat's custom-siliconflow runs
/// OpenAI); a provider configured for Anthropic is used as-is; a provider
/// with no configured protocol defaults to OpenAI. The DeepSeek settings key
/// and the hardcoded endpoint/model stay the fallback:
/// [resolveCompanionNoticeRoute] returns null when no custom provider
/// qualifies, and the host then builds the model exactly as before.
class CompanionNoticeRoute {
  const CompanionNoticeRoute({
    required this.provider,
    required this.protocol,
    required this.endpoint,
    required this.model,
    required this.key,
  });

  /// Usage-accounting label, e.g. 'custom-siliconflow'.
  final String provider;

  /// 'openai' or 'anthropic': which wire the triage speaks to [endpoint].
  final String protocol;

  /// '<baseUrl>/chat/completions' (OpenAI) or '<baseUrl>/anthropic/v1/messages'.
  final String endpoint;

  /// The provider's first model id.
  final String model;

  /// The provider's key from the local vault.
  final String key;
}

/// Resolves the triage route from the configured custom providers, or null.
///
/// A provider qualifies when it has a stored key in the local vault
/// ([ProviderKeyVault], Android Keystore, `provider_key_<id>`) and at least
/// one model. OpenAI-configured providers are preferred, Anthropic next,
/// anything else falls back to the first candidate (spoken as OpenAI).
/// Never throws: every failure degrades to null (DeepSeek fallback). A
/// provider created on a remote host has no local vault copy and is skipped;
/// changing provider takes effect the next time the bridge starts (toggle
/// the 通知桥接 switch off and on, or restart the app).
Future<CompanionNoticeRoute?> resolveCompanionNoticeRoute(Ref ref) async {
  try {
    final snapshot = await ref.read(customProvidersProvider.future);
    if (snapshot == null) return null;
    final keys = await ref.read(providerKeyVaultProvider).readAll();
    if (keys.isEmpty) return null;
    final candidates = <CustomProvider>[
      for (final provider in snapshot.providers)
        if ((keys[provider.id]?.trim().isNotEmpty ?? false) && provider.models.isNotEmpty) provider,
    ];
    if (candidates.isEmpty) return null;
    bool isOpenAi(CustomProvider p) =>
        p.api == ProviderApi.openaiCompletions || p.api == ProviderApi.openaiResponses;
    bool isAnthropic(CustomProvider p) => p.api == ProviderApi.anthropicMessages;
    final provider = candidates.firstWhere(
      isOpenAi,
      orElse: () => candidates.firstWhere(isAnthropic, orElse: () => candidates.first),
    );
    final protocol = isAnthropic(provider) && !isOpenAi(provider) ? 'anthropic' : 'openai';
    final base = provider.baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (base.isEmpty) return null;
    return CompanionNoticeRoute(
      provider: provider.id,
      protocol: protocol,
      endpoint: protocol == 'openai' ? '$base/chat/completions' : '$base/anthropic/v1/messages',
      model: provider.models.first.id,
      key: keys[provider.id]!.trim(),
    );
  } on Object {
    return null;
  }
}
