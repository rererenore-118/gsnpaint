// 説明文の "{変数名}" が、上にある Lambda の変数で決められているかを評価の前に調べる。
// 上に Lambda があるのに、その変数に無い名前を書いた要素は、評価しても置き換わらずに残る
// （書き間違いのことが多い）。上に Lambda が無い要素の "{...}" は GSN v3 のパターンの
// 未具体化の印として扱い、ここでは調べない。
part of 'main.dart';

/// Lambda の変数名の欄を、変数名のリストにする（build_gsn.py の parse_lambda_variables と同じ区切り）。
/// 「X」なら [X]、「system, sil」「system、sil」「system sil」なら [system, sil]。
List<String> lambdaVariables(String label) => label
    .trim()
    .split(RegExp(r'[,\s、，]+'))
    .where((s) => s.isNotEmpty)
    .toList();

/// 説明文の "{...}" の中の名前（重複は除く、出てきた順）。
List<String> placeholderNames(String label) {
  final names = <String>[];
  for (final m in _placeholderPattern.allMatches(label)) {
    final name = m.group(0)!.substring(1, m.group(0)!.length - 1).trim();
    if (name.isNotEmpty && !names.contains(name)) names.add(name);
  }
  return names;
}

/// 上に Lambda があるのに、どの Lambda の変数にも無い "{名前}" を持つ要素と、その名前。
/// 線を上へたどって見つかる Lambda の変数を、その要素で使える変数とする。
Map<int, List<String>> unknownPlaceholders(
    List<GsnNode> nodes, Iterable<GsnEdge> edges) {
  final byId = {for (final n in nodes) n.id: n};
  final parents = <int, List<int>>{};
  for (final e in edges) {
    (parents[e.toId] ??= []).add(e.fromId);
  }
  final result = <int, List<String>>{};
  for (final n in nodes) {
    if (!_gsnElementTypes.contains(n.type)) continue;
    final names = placeholderNames(n.label);
    if (names.isEmpty) continue;
    var hasLambda = false;
    final bound = <String>{};
    final seen = <int>{n.id};
    final stack = [...?parents[n.id]];
    while (stack.isNotEmpty) {
      final id = stack.removeLast();
      if (!seen.add(id)) continue;
      final p = byId[id];
      if (p == null) continue;
      if (p.type == GsnNodeType.lambda) {
        hasLambda = true;
        bound.addAll(lambdaVariables(p.label));
      }
      stack.addAll(parents[id] ?? const []);
    }
    if (!hasLambda) continue;
    final unknown = names.where((x) => !bound.contains(x)).toList();
    if (unknown.isNotEmpty) result[n.id] = unknown;
  }
  return result;
}

/// 値リスト（ValueList）の説明文を値のリストにする（build_gsn.py の parse_value_list と同じ区切り）。
/// 改行・カンマ・読点で区切る。空白は値の一部として残す。
List<String> valueListItems(String label) => label
    .split(RegExp(r'[\n,、，]+'))
    .map((s) => s.trim())
    .where((s) => s.isNotEmpty)
    .toList();

/// 値リストの見た目：値を 1 行に 1 つずつ「・」付きで並べる。
String valueListDisplay(String label) =>
    valueListItems(label).map((v) => '・$v').join('\n');
