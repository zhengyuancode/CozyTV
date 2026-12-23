import 'package:cozytv/engine/title_match.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('search may suggest a single edit without changing exact identity', () {
    for (final typo in ['两京十伍日', '两京十五', '两京十十五日', '两京五十日']) {
      expect(cozySimilarTitle(typo, '两京十五日 [4K]'), isTrue, reason: typo);
      expect(cozyTitleMatches(typo, '两京十五日'), isFalse);
    }
    expect(cozySimilarTitle('可能的爱', '不可能的爱'), isFalse);
    expect(cozySimilarTitle('电影名2', '电影名3'), isFalse);
    expect(cozySimilarTitle('电影名第一季', '电影名第二季'), isFalse);
    expect(cozySimilarTitle('爱你', '爱我'), isFalse);
    expect(cozySimilarTitle('两京十五日', '两京十五日'), isFalse);
  });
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
