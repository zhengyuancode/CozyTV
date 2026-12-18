import 'package:cozytv/engine/title_match.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('whole title matching keeps negation, extra words, sequels and year distinct', () {
    for (final title in [
      '不可能的爱',
      '遇见你我的爱',
      '可能的爱2',
      '可能的爱2（原声版）',
      '可能的爱 第二季',
      '可能的爱（2026）',
      '爱',
    ]) {
      expect(cozyTitleMatches('可能的爱', title), isFalse, reason: title);
    }
    expect(cozyTitleMatches('可能的爱', '可能的爱'), isTrue);
    expect(cozyTitleMatches('爱', '可能的爱'), isFalse);
    expect(cozyTitleMatches('!!!', '可能的爱'), isFalse);
  });

  test('cosmetic variations and explicit technical suffixes are accepted', () {
    for (final title in [
      '《可能的爱》',
      '可 能 的 爱',
      '可能的爱 [1080P]',
      '可能的爱（国语版）',
      '可能的爱(原声版)',
      '可能的爱 [蓝光] [中字]',
      '可能的爱【4K HDR10+ HEVC】',
      '可能的爱 [更新至第12集]',
    ]) {
      expect(cozyTitleMatches('可能的爱', title), isTrue, reason: title);
    }
    expect(cozyTitleMatches('Love Story', 'ＬＯＶＥ　ＳＴＯＲＹ [HD]'), isTrue);
    expect(cozyTitleMatches('阿凡达：水之道', '阿凡达·水之道'), isTrue);
  });
}
