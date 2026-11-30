import 'package:dsh_app/state/permission_default_repair.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

/// The test app's real patch shape (from the profile file the user sent):
/// a top-level list, the llm-pi-ai entry, providers as a mapping, the
/// compat block between apiKeyEnv and models.
const _fixed = '''- id: llm-pi-ai
  name: "@deepseek-ai/dsh-llm-pi-ai"
  config:
    providers:
      custom-siliconflow:
        displayName: 硅基流动
        api: openai-completions
        baseURL: https://api.siliconflow.cn/v1
        apiKeyEnv: CUSTOM_SILICONFLOW_API_KEY
        compat:
          supportsDeveloperRole: false
          supportsStore: false
          maxTokensField: max_tokens
          requiresReasoningContentOnAssistantMessages: true
        models:
          - id: deepseek-ai/DeepSeek-V4.1-Flash
            input:
              - text
              - image
- id: agent-default-model
  name: "@deepseek-ai/dsh-agent-default-model"
  config:
    provider: custom-siliconflow
    model: deepseek-ai/DeepSeek-V4.1-Flash
''';

const _compatLines =
    '        compat:\n'
    '          supportsDeveloperRole: false\n'
    '          supportsStore: false\n'
    '          maxTokensField: max_tokens\n'
    '          requiresReasoningContentOnAssistantMessages: true\n';

Map<String, Object?> _compatOf(String patch) {
  final rows = loadYaml(patch) as YamlList;
  final route = (rows[0] as YamlMap)['config']['providers']['custom-siliconflow'] as YamlMap;
  final compat = route['compat'] as YamlMap?;
  return compat == null ? {} : Map<String, Object?>.from(compat);
}

void main() {
  test('already fixed returns null', () {
    expect(withSiliconFlowCompat(_fixed), isNull);
  });

  test('a missing block is inserted after apiKeyEnv, nothing else changes', () {
    final missing = _fixed.replaceAll(_compatLines, '');
    final fixed = withSiliconFlowCompat(missing);
    expect(fixed, _fixed, reason: 'the fix must reproduce the known-good file exactly');
    expect(_compatOf(fixed!), {
      'supportsDeveloperRole': false,
      'supportsStore': false,
      'maxTokensField': 'max_tokens',
      'requiresReasoningContentOnAssistantMessages': true,
    });
  });

  test('a partial block gains only the missing keys, in place', () {
    const kept = '          supportsDeveloperRole: false\n';
    final partial = _fixed.replaceAll(_compatLines, '        compat:\n$kept');
    final fixed = withSiliconFlowCompat(partial);
    expect(fixed, _fixed);
    expect('supportsDeveloperRole: false'.allMatches(fixed!).length, 1);
  });

  test('an existing key keeps its value and is never duplicated', () {
    final otherValue = _fixed
        .replaceAll('supportsStore: false', 'supportsStore: true')
        .replaceAll(
          '          maxTokensField: max_tokens\n'
          '          requiresReasoningContentOnAssistantMessages: true\n',
          '',
        );
    final fixed = withSiliconFlowCompat(otherValue);
    expect(fixed, isNotNull);
    expect(_compatOf(fixed!), {
      'supportsDeveloperRole': false,
      'supportsStore': true,
      'maxTokensField': 'max_tokens',
      'requiresReasoningContentOnAssistantMessages': true,
    });
    expect('supportsStore:'.allMatches(fixed).length, 1);
  });

  test('no llm-pi-ai row returns null', () {
    const patch = '''- id: agent-default-model
  name: "@deepseek-ai/dsh-agent-default-model"
  config:
    provider: custom-siliconflow
    model: deepseek-ai/DeepSeek-V4.1-Flash
''';
    expect(withSiliconFlowCompat(patch), isNull);
  });

  test('no custom-siliconflow route returns null', () {
    const patch = '''- id: llm-pi-ai
  name: "@deepseek-ai/dsh-llm-pi-ai"
  config:
    providers:
      custom-deepseek:
        displayName: DeepSeek
        api: openai-completions
        baseURL: https://api.deepseek.com/v1
        apiKeyEnv: DEEPSEEK_API_KEY
        models:
          - id: deepseek-chat
''';
    expect(withSiliconFlowCompat(patch), isNull);
  });

  test('no apiKeyEnv line returns null', () {
    final noKey = _fixed
        .replaceAll(_compatLines, '')
        .replaceAll('        apiKeyEnv: CUSTOM_SILICONFLOW_API_KEY\n', '');
    expect(withSiliconFlowCompat(noKey), isNull);
  });

  test('malformed yaml returns null', () {
    expect(withSiliconFlowCompat('not: [valid yaml'), isNull);
    expect(withSiliconFlowCompat('just a string'), isNull);
  });
}
