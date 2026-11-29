import 'package:dsh_app/companion/companion_shared_context.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('screenTextSimilarity', () {
    test('identical texts are 1.0', () {
      expect(screenTextSimilarity('张三：晚上吃什么', '张三：晚上吃什么'), 1.0);
    });

    test('empty texts', () {
      expect(screenTextSimilarity('', ''), 1.0);
      expect(screenTextSimilarity('abc', ''), 0.0);
      expect(screenTextSimilarity('', 'abc'), 0.0);
    });

    test('one new message keeps similarity above the 0.8 dedup line', () {
      const before = '微信 张三 晚上吃什么 李四 火锅吧 王五 也行 张三 那就七点见 李四 好';
      const after = '微信 张三 晚上吃什么 李四 火锅吧 王五 也行 张三 那就七点见 李四 好 张三 记得带伞';
      expect(screenTextSimilarity(before, after), greaterThanOrEqualTo(0.8));
    });

    test('a different conversation scores low', () {
      expect(screenTextSimilarity('张三：晚上吃什么', '淘宝 订单已发货 请确认收货'), lessThan(0.5));
    });

    test('whitespace and case do not matter', () {
      expect(screenTextSimilarity('ABC def', 'abcDEF'), 1.0);
    });

    test('single-rune texts fall back to equality', () {
      expect(screenTextSimilarity('好', '好'), 1.0);
      expect(screenTextSimilarity('好', '坏'), 0.0);
    });
  });

  group('screenTitle', () {
    test('first non-empty line wins', () {
      expect(screenTitle('张三：晚上吃什么\n李四：火锅吧'), '张三：晚上吃什么');
      expect(screenTitle('\n\n  \n李四：火锅吧\n张三：好'), '李四：火锅吧');
    });

    test('long lines cut at the last sentence break inside the limit', () {
      const text = '这是一个很长很长的句子，里面有很多内容。然后还有第二句。';
      expect(screenTitle(text, maxRunes: 20), '这是一个很长很长的句子，里面有很多内容。');
    });

    test('long lines without a break truncate with an ellipsis', () {
      const text = 'abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJ';
      expect(screenTitle(text, maxRunes: 10), 'abcdefghij…');
    });

    test('a bare app name joins the next line', () {
      expect(screenTitle('微信\n张三：晚上吃什么'), '微信 张三：晚上吃什么');
    });

    test('empty text has no title', () {
      expect(screenTitle('  \n  '), '');
    });
  });

  group('screenAppDisplayName', () {
    test('known packages map to Chinese names', () {
      expect(screenAppDisplayName('com.tencent.mm'), '微信');
      expect(screenAppDisplayName('com.facebook.aura'), 'Muse');
      expect(screenAppDisplayName('io.github.ccch1mneyyy.dsh_app.test'), 'DSH Go 测试');
    });

    test('unknown packages fall back to the package name', () {
      expect(screenAppDisplayName('com.example.unknown'), 'com.example.unknown');
    });
  });

  group('screenSceneLabel', () {
    test('known scenes map to Chinese labels', () {
      expect(screenSceneLabel('chatting'), '聊天');
      expect(screenSceneLabel('video'), '看视频');
      expect(screenSceneLabel('reading'), '阅读');
    });

    test('unknown scenes fall back to the raw scene', () {
      expect(screenSceneLabel('coding'), 'coding');
    });
  });
}
