// "{変数名}" が上の Lambda の変数で決められているかの検査（lib/placeholder_check.dart）と、
// 値リスト（ValueList）の要素のテスト。
// main.dart が dart:html を使うので、ブラウザで動かす:
//   flutter test --platform chrome test/placeholder_check_test.dart
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:gsnpaint/main.dart';

GsnNode node(int id, GsnNodeType type, [String label = '']) =>
    GsnNode(id: id, type: type, position: Offset.zero, label: label);

void main() {
  test('Lambda の変数名はカンマ・読点・空白で区切る', () {
    expect(lambdaVariables('X'), ['X']);
    expect(lambdaVariables(' system, sil '), ['system', 'sil']);
    expect(lambdaVariables('system、sil'), ['system', 'sil']);
    expect(lambdaVariables('system sil'), ['system', 'sil']);
    expect(lambdaVariables(''), isEmpty);
  });

  test('説明文の {名前} を重複なしで取り出す', () {
    expect(placeholderNames('{system}はSIL{sil}で{system}'), ['system', 'sil']);
    expect(placeholderNames('変数なし'), isEmpty);
  });

  // Map → Lambda(vars) → Goal(goal) → Evidence(evidence)
  Map<int, List<String>> check(String vars, String goal, [String evidence = '']) {
    final nodes = [
      node(1, GsnNodeType.map),
      node(2, GsnNodeType.lambda, vars),
      node(3, GsnNodeType.goal, goal),
      node(4, GsnNodeType.evidence, evidence),
    ];
    final edges = [GsnEdge(1, 2), GsnEdge(2, 3), GsnEdge(3, 4)];
    return unknownPlaceholders(nodes, edges);
  }

  test('上の Lambda の変数にある名前だけなら何も出さない', () {
    expect(check('X', '{X}は十分に軽減された', '{X}の試験結果'), isEmpty);
    expect(check('system, sil', '{system}はSIL{sil}'), isEmpty);
  });

  test('上の Lambda の変数に無い名前を書いた要素を見つける（下の要素も含む）', () {
    expect(check('X', '{Y}は十分に軽減された'), {3: ['Y']});
    expect(check('system, sil', '{System}はSIL{sil}', '{level}'),
        {3: ['System'], 4: ['level']});
  });

  test('入れ子の Lambda は外側の変数も使える', () {
    final nodes = [
      node(1, GsnNodeType.lambda, 'system'),
      node(2, GsnNodeType.lambda, 'sil'),
      node(3, GsnNodeType.goal, '{system}はSIL{sil}'),
    ];
    expect(unknownPlaceholders(nodes, [GsnEdge(1, 2), GsnEdge(2, 3)]), isEmpty);
  });

  test('上に Lambda が無い {名前} は GSN v3 のパターンの印なので調べない', () {
    final nodes = [
      node(1, GsnNodeType.goal, '{システム}は安全である'),
      node(2, GsnNodeType.evidence, '{システム}の試験'),
    ];
    expect(unknownPlaceholders(nodes, [GsnEdge(1, 2)]), isEmpty);
  });

  test('値リストは改行・カンマ・読点で区切り、1 行に 1 つずつ「・」付きで見せる', () {
    expect(valueListItems('過速度, 過熱、電源喪失\n通信 途絶\n\n'),
        ['過速度', '過熱', '電源喪失', '通信 途絶']);
    expect(valueListDisplay('過速度、過熱'), '・過速度\n・過熱');
    expect(valueListDisplay(''), '');
  });

  test('値リストは評価エンジンの ValueList と対応し、下に何も付けられない', () {
    final list = node(1, GsnNodeType.valueList, '過速度, 過熱');
    expect(list.toJson()['gsn_type'], 'ValueList');
    expect(GsnNode.fromJson(list.toJson()).type, GsnNodeType.valueList);
    expect(
        connectionBlockedReason(list, node(2, GsnNodeType.goal), const []),
        isNotNull);
    expect(
        connectionBlockedReason(node(0, GsnNodeType.map), list, const []),
        isNull);
  });
}
