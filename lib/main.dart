// GSNエディタのFlutterフロントエンド（Webアプリ）。
// パレットからノードをドラッグして配置し、▶ボタンでPGSNの評価結果をダイアログ表示する
// （評価はブラウザ内のPython＝Pyodideで行い、サーバは使わない）。
// エディタ状態はブラウザのSharedPreferencesに自動保存される。

import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'dart:convert';
import 'dart:html' as html;
// dart:typed_data は package:flutter/services.dart が再エクスポートするため不要
import 'dart:ui' as ui;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart' show FirebaseFirestore;
import 'firebase_options.dart';
import 'account_dialog.dart';
import 'cloud_diagram_dialogs.dart';
import 'cloud_diagram_service.dart';
import 'cloud_csv_service.dart';
import 'cloud_csv_dialogs.dart';
import 'crypto_dialogs.dart';
import 'crypto_service.dart';
import 'browser_eval.dart';
import 'node_edit_dialog.dart';
import 'edge_edit_dialog.dart';
import 'diagram_settings_dialog.dart';
import 'editor_shortcuts.dart';
import 'survey.dart';
import 'survey_dialog.dart';
import 'survey_service.dart';

// PDF出力（評価前の編集中の図・評価結果の図の両方で使う）
part 'pdf_export.dart';
part 'module_interface.dart';
part 'module_resolver.dart';
part 'record_edges.dart';
part 'placeholder_check.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // ★追加(接続キャンセル): 右クリックを「接続のキャンセル」に割り当てるため、
  // ブラウザ標準のコンテキストメニューを止める。
  BrowserContextMenu.disableContextMenu();
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  // 開発時の動作確認用: --dart-define=USE_FIREBASE_EMULATOR=true で起動したときだけ、
  // 本物の Firebase ではなくローカルのエミュレータ（firebase emulators:start）につなぐ。
  if (const bool.fromEnvironment('USE_FIREBASE_EMULATOR')) {
    await FirebaseAuth.instance.useAuthEmulator('localhost', 9099);
    FirebaseFirestore.instance.useFirestoreEmulator('localhost', 8080);
  }
  // 確認メール・パスワード再設定メールを日本語で送る。
  // 注意: エミュレータへの接続より前に Auth の操作をすると本物の Firebase に接続されたままになるため、
  // 必ず上のエミュレータ設定の後に呼ぶ。
  await FirebaseAuth.instance.setLanguageCode('ja');
  runApp(const MaterialApp(
    debugShowCheckedModeBanner: false,
    home: GsnEditor(),
  ));
}

// 評価用Python（build_gsn.py）の gsn_type 文字列と1対1対応する（_gsnTypeName() で変換）。
// goal〜evidence がGSNの基本要素、lambda〜x がPGSN拡張のDSL要素。
enum GsnNodeType {
  goal,
  strategy,
  context,
  evidence,
  undeveloped,
  assumption,
  justification,
  defeater, // ★追加: Confidence Argument対応。GSNノードへの疑義(反論)を表すノード
            // （PGSN v0.0.4以降はGoal/Strategy/Evidence/Defeaterのどれにも付けられる）
  awayGoal, // ★追加(GSN v3 モジュール拡張): 別のモジュールで論じられている主張を参照するゴール
  awaySolution, // 別のモジュールの Evidence（GSN の規格では Solution）を参照する要素
  awayContext, // 別のモジュールの Context を参照する要素
  awayAssumption, // 別のモジュールの Assumption を参照する要素
  awayJustification, // 別のモジュールの Justification を参照する要素
  moduleReference, // ★追加(GSN v3 1:4.2): 参照先のモジュールの論証全体を指す要素
  contractReference, // ★追加(GSN v3 1:4.2): 契約モジュール全体を指す要素
  instantiationData, // ★追加(GSN v3 1:3.5): テンプレートの具体化データへの参照（GSN の要素ではない）
  archModule, // ★追加(GSN v3 1:4.4): アーキテクチャ図のモジュール
  archContract, // ★追加(GSN v3 1:4.4): アーキテクチャ図の契約モジュール
  recordAccess,
  lambda,
  application,
  map,
  stringLiteral,
  recordLabel,
  record,
  x,
  fileList,
  valueList, // 値を並べて書いたリスト（「過速度, 過熱」）。CSV を使わずに Map に値を渡す
}

// Context/Assumption/JustificationはGSN標準のInContextOf関係を持つ要素で、
// いずれも親ノードの横に配置し、横方向にエッジを繋ぐ（レイアウト・描画の両方で共用）。
// これらは葉ノード（自身はさらに子を持たない）という前提で共用している。
const Set<GsnNodeType> _sideAttachedTypes = {
  GsnNodeType.context,
  GsnNodeType.assumption,
  GsnNodeType.justification,
  GsnNodeType.awayContext,
  GsnNodeType.awayAssumption,
  GsnNodeType.awayJustification,
};

// ★追加(GSN v3 モジュール拡張): Away 要素と、それが参照する先の要素の種類の対応。
// 「公開」の印を付けられるのは、参照先になれるこの右側の種類だけ。
const Map<GsnNodeType, GsnNodeType> _awayTargetTypes = {
  GsnNodeType.awayGoal: GsnNodeType.goal,
  GsnNodeType.awaySolution: GsnNodeType.evidence,
  GsnNodeType.awayContext: GsnNodeType.context,
  GsnNodeType.awayAssumption: GsnNodeType.assumption,
  GsnNodeType.awayJustification: GsnNodeType.justification,
};

// 上の対応の逆向き。編集ダイアログで普通の要素を Away 要素に切り替えるときに使う。
const Map<GsnNodeType, GsnNodeType> _awayTypeOf = {
  GsnNodeType.goal: GsnNodeType.awayGoal,
  GsnNodeType.evidence: GsnNodeType.awaySolution,
  GsnNodeType.context: GsnNodeType.awayContext,
  GsnNodeType.assumption: GsnNodeType.awayAssumption,
  GsnNodeType.justification: GsnNodeType.awayJustification,
};

// ★追加(Defeater): Defeaterは「親の横に付く」点はContext等と同じだが、
// 自分自身の下に反論への応答(Rebuttal)チェーンを展開できる点が異なるため、
// レイアウト計算では区別できるよう専用セットを用意する。
// - _expandableSideTypes: 「横に付くが、自分の下にも子を展開する」ノード
// - _allSideTypes: レイアウト上「親の横バケット」に振り分けるノード全体（既存の副作用を避けるため
//   エッジ描画の横方向判定(_sideAttachedTypes)はこれまで通り据え置き、Defeaterはそちらに含めない）
const Set<GsnNodeType> _expandableSideTypes = {
  GsnNodeType.defeater,
};
const Set<GsnNodeType> _allSideTypes = {
  ..._sideAttachedTypes,
  ..._expandableSideTypes,
};

// ★追加(Dialectic): GSN v3のDialectic拡張における"challenges"関係。
// SupportedBy/InContextOfとは別の第三の関係性として、エッジの終点(to)がDefeaterであることから判定する
// （エッジ自体にrelation種別を保存するのではなく、ノード種別から導出する。値が常に一致し不整合が起きないため）。
bool _isChallengesEdge(GsnNode toNode) => toNode.type == GsnNodeType.defeater;

// ★追加(Dialectic): 破線を描画する共通ヘルパー。"challenges"エッジとinDoubt状態のDefeaterの枠線に使う。
void _drawDashedPath(Canvas canvas, Path path, Paint paint,
    {double dashWidth = 5, double dashGap = 4}) {
  for (final metric in path.computeMetrics()) {
    double distance = 0;
    while (distance < metric.length) {
      final len = min(dashWidth, metric.length - distance);
      canvas.drawPath(metric.extractPath(distance, distance + len), paint);
      distance += dashWidth + dashGap;
    }
  }
}

// ★追加(Dialectic): DefeaterがGSN v3の言うdefeated(有効な裏付けあり)かinDoubt(未対応)かを判定する。
// 「未開発(Undeveloped)なGoal的主張による疑義はinDoubt、実際の裏付け(Evidence等)を伴う主張はdefeated」
// という区別に対応：子(=Defeater自身の主張を支える内容)がUndeveloped以外の形で存在すればdefeated。
// ★変更(PGSN v0.0.4): Defeater自身にもDefeaterが付く（反証への反証）ようになった。
// 子のDefeaterは「支え(support)」ではなく「このDefeaterへの疑義」なので、裏付けとは数えない。
bool _isDefeaterBacked(
    GsnNode defeaterNode, List<GsnNode> allNodes, List<GsnEdge> edges) {
  final nodeMap = {for (final n in allNodes) n.id: n};
  for (final e in edges) {
    if (e.fromId != defeaterNode.id) continue;
    final child = nodeMap[e.toId];
    if (child != null &&
        child.type != GsnNodeType.undeveloped &&
        child.type != GsnNodeType.defeater) {
      return true;
    }
  }
  return false;
}

class GsnNode {
  final int id;
  GsnNodeType type; // 編集ダイアログで普通の要素と Away 要素を切り替える
  Offset position;
  double width;
  double height;
  String label;
  // ★追加(PGSN v0.0.4): 支持(support)が未展開であることを示す印（GSN規格の Undeveloped）。
  // GSN規格どおり、独立したノードではなくこのノードの下辺に小さな菱形として描く。
  // エディタでは Goal / Strategy の編集ダイアログで付け外しし、評価結果では評価用Pythonが付ける。
  bool undeveloped;
  // ★追加(GSN v3 モジュール拡張): Away 要素が参照するモジュールの名前。Away 要素以外では空。
  String module;
  // ★追加(GSN v3 モジュール拡張): 他の図の Away 要素から参照してよい要素に付ける「公開」の印。
  bool public;
  // ★追加(GSN v3 構造の抽象化): Choice（選択）。null なら付けない。付けると、この要素から
  // 下の子へ向かう線（SupportedBy）を黒い菱形でまとめ、子のうちどれか（m 個）で支えることを表す。
  // 文字列は菱形の横に書く注記（"1 of 3" など）で、空でもよい。評価には送らない。
  String? choice;
  // ★追加(GSN v3 2:8.1.6): Choice の菱形の手前（幹）に付ける Multiplicity / Optionality。
  // 選んだ子の全体に対する個数を表す。Choice が無ければ使わない。
  EdgeMultiplicity choiceMultiplicity;
  String choiceCardinality;
  // ★追加(GSN v3 1:5 確信の論証): 要素に付ける ACP（Assurance Claim Point）の識別子。空なら付けない。
  // 成果物を参照する要素（Evidence / Context とその Away 版）に、下辺の黒い四角として描く。
  String acp;
  // ★追加(GSN v3 1:4.2): 「契約で支える予定」の印。Goal だけに付き、未展開とは両立しない。
  bool contractPending;
  // 評価結果の Away 要素に付ける、参照先が見つかったかどうか。保存はしない（評価のたびに確かめる）。
  AwayStatus? awayStatus;
  // 「参照先を差し込んで評価」で差し込んだ部分の一番上の要素に付ける、参照先のモジュール名。
  // 評価に送るときと評価結果に付いて、結果の画面で境目を描くのに使う。保存はしない。
  String inlinedFrom = '';

  GsnNode({
    required this.id,
    required this.type,
    required this.position,
    this.width = 100,
    this.height = 60,
    String? label,
    this.undeveloped = false,
    this.module = '',
    this.public = false,
    this.choice,
    this.choiceMultiplicity = EdgeMultiplicity.none,
    this.choiceCardinality = '',
    this.acp = '',
    this.contractPending = false,
  }) : label = label ?? _displayName(type);

  // 中身を写した新しいノード（コピー＆ペースト、操作履歴、モジュールの差し込みに使う）
  GsnNode copy({int? id, Offset? position}) => GsnNode(
        id: id ?? this.id,
        type: type,
        position: position ?? this.position,
        width: width,
        height: height,
        label: label,
        undeveloped: undeveloped,
        module: module,
        public: public,
        choice: choice,
        choiceMultiplicity: choiceMultiplicity,
        choiceCardinality: choiceCardinality,
        acp: acp,
        contractPending: contractPending,
      );

  // 編集ダイアログの内容を反映する。「別の図を参照する」に応じて普通の要素と Away 要素を切り替える。
  void applyEdit(NodeEditResult result) {
    final baseType = _awayTargetTypes[type] ?? type;
    final awayType = _awayTypeOf[baseType];
    label = result.label;
    if (awayType != null) type = result.isAway ? awayType : baseType;
    module = result.module;
    public = result.isPublic;
    undeveloped = result.isUndeveloped;
    choice = result.choice;
    choiceMultiplicity = result.choiceMultiplicity;
    choiceCardinality = result.choiceCardinality;
    acp = result.acp;
    contractPending = result.contractPending;
    awayStatus = null;
  }

  // id だけを付け替えた写し（モジュールの部分木を差し込むときに使う）
  GsnNode copyWithId(int newId) => copy(id: newId);



  factory GsnNode.fromJson(Map<String, dynamic> json) {
    return GsnNode(
      id: json['id'],
      type: GsnNodeType.values.firstWhere(
        (e) => _gsnTypeName(e) == json['gsn_type'],
        orElse: () => GsnNodeType.goal,
      ),
      position: Offset(json['position_x'], json['position_y']),
      width: json['width'] ?? 100,
      height: json['height'] ?? 60,
      label: json['description'],
      undeveloped: json['undeveloped'] == true,
      module: json['module'] ?? '',
      public: json['public'] == true,
      choice: json['choice'] as String?,
      choiceMultiplicity: edgeMultiplicityFromJson(json['choice_multiplicity']),
      choiceCardinality: json['choice_cardinality'] as String? ?? '',
      acp: json['acp'] as String? ?? '',
      contractPending: json['contract_pending'] == true,
    )..inlinedFrom = json['inlined_from'] as String? ?? '';
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'gsn_type': _gsnTypeName(type),
        'description': label,
        'position_x': position.dx,
        'position_y': position.dy,
        'width': width,
        'height': height,
        if (undeveloped) 'undeveloped': true,
        if (module.isNotEmpty) 'module': module,
        if (public) 'public': true,
        if (choice != null) 'choice': choice,
        if (choice != null && choiceMultiplicity != EdgeMultiplicity.none)
          'choice_multiplicity': edgeMultiplicityToJson(choiceMultiplicity),
        if (choice != null && choiceCardinality.isNotEmpty)
          'choice_cardinality': choiceCardinality,
        if (acp.isNotEmpty) 'acp': acp,
        if (contractPending) 'contract_pending': true,
      };

  // 画面に出す要素の名前。PGSN に合わせて保存形式と同じ名前（Evidence など）を使う。
  // （GSN の規格では Evidence にあたる要素を Solution と呼ぶが、画面も Evidence にそろえる）
  static String _displayName(GsnNodeType t) => switch (t) {
        GsnNodeType.moduleReference => 'Module Reference',
        GsnNodeType.contractReference => 'Contract Reference',
        GsnNodeType.instantiationData => 'Instantiation Data',
        GsnNodeType.archModule => 'Module',
        GsnNodeType.archContract => 'Contract',
        GsnNodeType.valueList => 'List',
        _ => _gsnTypeName(t),
      };

  // 評価用Python（build_gsn.py）が期待する文字列と完全一致させる必要がある。
  static String _gsnTypeName(GsnNodeType t) {
    switch (t) {
      case GsnNodeType.goal:
        return 'Goal';
      case GsnNodeType.strategy:
        return 'Strategy';
      case GsnNodeType.context:
        return 'Context';
      case GsnNodeType.evidence:
        return 'Evidence';
      case GsnNodeType.undeveloped:
        return 'Undeveloped';
      case GsnNodeType.assumption:
        return 'Assumption';
      case GsnNodeType.justification:
        return 'Justification';
      case GsnNodeType.defeater: // ★追加(Defeater)
        return 'Defeater';
      case GsnNodeType.awayGoal:
        return 'AwayGoal';
      case GsnNodeType.awaySolution:
        return 'AwaySolution';
      case GsnNodeType.awayContext:
        return 'AwayContext';
      case GsnNodeType.awayAssumption:
        return 'AwayAssumption';
      case GsnNodeType.awayJustification:
        return 'AwayJustification';
      case GsnNodeType.moduleReference:
        return 'ModuleReference';
      case GsnNodeType.contractReference:
        return 'ContractReference';
      case GsnNodeType.instantiationData:
        return 'InstantiationData';
      case GsnNodeType.archModule:
        return 'ArchModule';
      case GsnNodeType.archContract:
        return 'ArchContract';
      case GsnNodeType.record:
        return 'Record';
      case GsnNodeType.recordAccess:
        return 'RecordAccess';
      case GsnNodeType.lambda:
        return 'Lambda';
      case GsnNodeType.application:
        return 'Application';
      case GsnNodeType.map:
        return 'Map';
       case GsnNodeType.stringLiteral:
         return 'StringLiteral';
      case GsnNodeType.recordLabel:
        return 'RecordLabel';
      case GsnNodeType.x:
        return 'X';
      case GsnNodeType.fileList:
        return 'FileList';
      case GsnNodeType.valueList:
        return 'ValueList';
    }
  }
}

// GSN v3 1:4.3.2: Away Goal は参照元の図で分解できない。Goal の下に主張を支える子
// （Context などの横に付く要素と Defeater 以外）があるかを調べる。
bool hasSupportingChild(GsnNode node, List<GsnNode> nodes, Iterable<GsnEdge> edges) {
  if ((_awayTargetTypes[node.type] ?? node.type) != GsnNodeType.goal) return false;
  return edges.any((e) =>
      e.fromId == node.id &&
      nodes.any((c) => c.id == e.toId && !_allSideTypes.contains(c.type)));
}

// GSN v3 1:4.3.2: Away Goal に支える子をつなぐ接続かどうか。Context などの横に付く要素と
// Defeater は分解にあたらないのでつなげる。
bool wouldDecomposeAwayGoal(GsnNode parent, GsnNode child) =>
    parent.type == GsnNodeType.awayGoal && !_allSideTypes.contains(child.type);

// 子を持たない要素。評価（build_gsn.py）はこれらの子をすべて捨てる。
// GSN v3 でも Context / Assumption / Justification は InContextOf の先で、さらに子を持たない。
const Set<GsnNodeType> _leafTypes = {
  ..._sideAttachedTypes,
  GsnNodeType.undeveloped,
  // 論証は参照先のモジュールにあるので、参照元の図では下に何も付けない
  GsnNodeType.moduleReference,
  GsnNodeType.contractReference,
  // 値はノードの中に書くので、下に何も付けない
  GsnNodeType.valueList,
};

// ★追加: 論証の一部ではない記号。評価には送らない。
// Instantiation Data Reference（1:3.5）は GSN の要素ではなく、アーキテクチャ図の記号（1:4.4）は
// 論証の中身ではなくモジュールどうしの関係を表す。
const Set<GsnNodeType> _architectureTypes = {
  GsnNodeType.archModule,
  GsnNodeType.archContract,
};
const Set<GsnNodeType> _nonArgumentTypes = {
  GsnNodeType.instantiationData,
  ..._architectureTypes,
};

// 別の図（モジュール）を指す参照要素（論証全体を指すもの）
const Set<GsnNodeType> _wholeModuleReferenceTypes = {
  GsnNodeType.moduleReference,
  GsnNodeType.contractReference,
};

// Defeater だけを子に取れる要素。中身の論証を持たない（Away Solution は参照先にある）。
const Set<GsnNodeType> _defeaterOnlyParents = {
  GsnNodeType.evidence,
  GsnNodeType.awaySolution,
};

// Strategy の下に付けられる要素。build_gsn.py が sub_goals として使う種類と、横に付く要素。
// これ以外（String、Lambda など）は評価で黙って捨てられる。
const Set<GsnNodeType> _strategyChildTypes = {
  GsnNodeType.goal,
  GsnNodeType.awayGoal,
  GsnNodeType.strategy,
  GsnNodeType.evidence,
  GsnNodeType.awaySolution,
  GsnNodeType.moduleReference,
  GsnNodeType.contractReference,
  GsnNodeType.undeveloped,
  GsnNodeType.application,
  GsnNodeType.map,
  GsnNodeType.recordAccess,
  GsnNodeType.x,
  ..._allSideTypes,
};

/// parent → child の線を引けるか。引けないときは画面に出す理由を、引けるときは null を返す。
/// 評価で使われない線（黙って捨てられる線）と、評価が止まらなくなる輪を作らせない。
/// λ 系（Lambda・Application・Map・Record など）の下は、評価側の構造に任せて調べない。
String? connectionBlockedReason(
    GsnNode parent, GsnNode child, Iterable<GsnEdge> edges,
    {bool contractModule = false}) {
  String name(GsnNodeType t) => GsnNode._displayName(t);
  if (parent.id == child.id) return '自分自身にはつなげません。';
  if (edges.any((e) => e.fromId == parent.id && e.toId == child.id)) {
    return 'この 2 つはすでにつながっています。';
  }
  // アーキテクチャ図の記号はモジュールどうしの関係だけを表し、論証の要素とはつながない
  final parentArch = _architectureTypes.contains(parent.type);
  final childArch = _architectureTypes.contains(child.type);
  if (parentArch != childArch) {
    return 'アーキテクチャ図の Module / Contract は、Module / Contract どうしでだけつなげます。';
  }
  if (parentArch) {
    // モジュールどうしは双方向に支え合ってよい（1:4.5.2）ので、輪の検査はしない
    if (edges.any((e) => e.fromId == child.id && e.toId == parent.id)) {
      return 'この 2 つはすでにつながっています。両端の矢じりは線をクリックして変えられます。';
    }
    return null;
  }
  // Instantiation Data Reference は、テンプレートの一番上の要素へ点線を 1 本引くだけ
  if (child.type == GsnNodeType.instantiationData) {
    return 'Instantiation Data からテンプレートの一番上の要素へ線を引いてください。';
  }
  if (parent.type == GsnNodeType.instantiationData) {
    if (!_gsnElementTypes.contains(child.type) &&
        !_wholeModuleReferenceTypes.contains(child.type)) {
      return 'Instantiation Data は GSN の要素にだけつなげます。';
    }
    if (edges.any((e) => e.fromId == parent.id)) {
      return 'Instantiation Data がつなげるのは、テンプレートの一番上の要素 1 つだけです。';
    }
    return null;
  }
  // child から下へたどって parent に着くなら、つなぐと輪になる
  final seen = <int>{};
  final stack = [child.id];
  while (stack.isNotEmpty) {
    final id = stack.removeLast();
    if (id == parent.id) {
      return 'つなぐと線が輪になり、評価できなくなります。';
    }
    if (!seen.add(id)) continue;
    for (final e in edges) {
      if (e.fromId == id) stack.add(e.toId);
    }
  }
  // 契約モジュール（1:4.7）では、Away Goal を Goal / Strategy / Away Goal で支えてよい（1:4.2 表 1:4-2）
  if (contractModule &&
      parent.type == GsnNodeType.awayGoal &&
      const {GsnNodeType.goal, GsnNodeType.strategy, GsnNodeType.awayGoal}
          .contains(child.type)) {
    return null;
  }
  if (wouldDecomposeAwayGoal(parent, child)) {
    return contractModule
        ? '契約モジュールでも、Away Goal を支えられるのは Goal / Strategy / Away Goal だけです。'
        : 'Away Goal の下に支える子は付けられません。論証は参照先の図に書きます。'
            '（契約モジュールでは付けられます。ファイル ▸ 図の設定）';
  }
  if (_leafTypes.contains(parent.type)) {
    return '${name(parent.type)} の下には何も付けられません。';
  }
  if (_defeaterOnlyParents.contains(parent.type) &&
      child.type != GsnNodeType.defeater) {
    return '${name(parent.type)} の下に付けられるのは Defeater だけです。';
  }
  if (parent.type == GsnNodeType.strategy &&
      !_strategyChildTypes.contains(child.type)) {
    return 'Strategy の下に ${name(child.type)} は付けられません。';
  }
  return null;
}

// 別の図（モジュール）を参照する要素か。Away 要素と Module Reference。
bool _refersToModuleType(GsnNodeType t) =>
    _awayTargetTypes.containsKey(t) || _wholeModuleReferenceTypes.contains(t);

// 参照先のモジュール名が入っていて、評価の前に読み込む必要がある要素か。
bool _refersToModule(GsnNode n) =>
    _refersToModuleType(n.type) && n.module.isNotEmpty;

// エッジの向きは from（親）→ to（子）。Flaskへ送る際も同じ向きで送信する。
class GsnEdge {
  final int fromId;
  final int toId;
  // ★追加(GSN v3 構造の抽象化): 線に付ける Multiplicity（黒丸）/ Optionality（白丸）の印と、
  // 黒丸の横に書く個数（n、0..x など）。パターン用の記法で、評価には送らない。
  EdgeMultiplicity multiplicity;
  String cardinality;
  // ★追加(GSN v3 1:5): 関係に付ける ACP の識別子。空なら付けない。線の途中に黒い四角で描く。
  String acp;
  // ★追加(GSN v3 1:4.4 アーキテクチャ図): モジュールどうしの線の両端の矢じり（終点側と始点側）と、
  // 線がつながるモジュールインタフェースの名前（モジュールの縁の小さな四角に添える）。
  // アーキテクチャ図の記号（Module / Contract）どうしの線でだけ使う。
  ModuleLinkEnd archHead;
  ModuleLinkEnd archTail;
  String fromInterface;
  String toInterface;
  // PGSN の Record: Record → 値の線（一本線、キー名で入れる）と、親 → Record の線
  // （二重線、キー名の値を取り出す）。評価に送るときは RecordLabel / RecordAccess の要素に戻す。
  RecordLink recordLink;
  String recordKey;
  GsnEdge(this.fromId, this.toId,
      {this.multiplicity = EdgeMultiplicity.none,
      this.cardinality = '',
      this.acp = '',
      this.archHead = ModuleLinkEnd.supported,
      this.archTail = ModuleLinkEnd.none,
      this.fromInterface = '',
      this.toInterface = '',
      this.recordLink = RecordLink.none,
      this.recordKey = ''});

  factory GsnEdge.fromJson(Map<String, dynamic> json) {
    return GsnEdge(
      json['from'],
      json['to'],
      multiplicity: edgeMultiplicityFromJson(json['multiplicity']),
      cardinality: json['cardinality'] as String? ?? '',
      acp: json['acp'] as String? ?? '',
      archHead: moduleLinkEndFromJson(json['arch_head'], ModuleLinkEnd.supported),
      archTail: moduleLinkEndFromJson(json['arch_tail'], ModuleLinkEnd.none),
      fromInterface: json['from_interface'] as String? ?? '',
      toInterface: json['to_interface'] as String? ?? '',
      recordLink: recordLinkFromJson(json['record']),
      recordKey: json['record_key'] as String? ?? '',
    );
  }

  // 印を保ったまま、つなぐ要素の id だけを付け替えた写し（コピー＆ペーストや履歴に使う）
  GsnEdge copyWith({int? fromId, int? toId}) => GsnEdge(
      fromId ?? this.fromId, toId ?? this.toId,
      multiplicity: multiplicity,
      cardinality: cardinality,
      acp: acp,
      archHead: archHead,
      archTail: archTail,
      fromInterface: fromInterface,
      toInterface: toInterface,
      recordLink: recordLink,
      recordKey: recordKey);

  Map<String, dynamic> toJson() => {
        'from': fromId,
        'to': toId,
        if (edgeMultiplicityToJson(multiplicity) != null)
          'multiplicity': edgeMultiplicityToJson(multiplicity),
        if (cardinality.isNotEmpty) 'cardinality': cardinality,
        if (acp.isNotEmpty) 'acp': acp,
        if (archHead != ModuleLinkEnd.supported) 'arch_head': archHead.name,
        if (archTail != ModuleLinkEnd.none) 'arch_tail': archTail.name,
        if (fromInterface.isNotEmpty) 'from_interface': fromInterface,
        if (toInterface.isNotEmpty) 'to_interface': toInterface,
        if (recordLink != RecordLink.none) 'record': recordLink.name,
        if (recordLink != RecordLink.none) 'record_key': recordKey,
      };
}

// Undo/Redo用スナップショット
class _DiagramSnapshot {
  final List<GsnNode> nodes;
  final List<GsnEdge> edges;
  final int nodeCounter;

  _DiagramSnapshot({
    required this.nodes,
    required this.edges,
    required this.nodeCounter,
  });

  factory _DiagramSnapshot.capture(
      List<GsnNode> nodes, List<GsnEdge> edges, int nodeCounter) {
    return _DiagramSnapshot(
      nodes: nodes
          .map((n) => n.copy())
          .toList(),
      edges: edges.map((e) => e.copyWith()).toList(),
      nodeCounter: nodeCounter,
    );
  }
}

class GsnEditor extends StatefulWidget {
  const GsnEditor({super.key});

  @override
  State<GsnEditor> createState() => _GsnEditorState();
}

class _GsnEditorState extends State<GsnEditor> {
  final TransformationController _tc = TransformationController();
  final Size _worldSize = const Size(4000, 4000);

  final List<GsnNode> _nodes = [];
  final List<GsnEdge> _edges = [];
  // 図そのものの設定（契約モジュールか、モジュールの説明、パターン定義）
  DiagramInfo _diagramInfo = DiagramInfo();
  int _nodeCounter = 0; // 採番用カウンタ。削除しても減らさないため一意性が保たれる。
  bool _deleteMode = false;
  // エッジ接続の途中状態: 1回目クリックで選択したノードID。nullなら未選択。
  int? _connecting;
  // ★追加(接続プレビュー): 接続待ちのあいだカーソルを追う線の終点（シーン座標）。
  // setStateではなくValueNotifierで保持し、プレビュー線のレイヤーだけを塗り直す
  // （マウスを動かすたびに図全体をrebuildすると、ノードが増えたときに重くなるため）。
  final ValueNotifier<Offset?> _connectPreviewEnd = ValueNotifier<Offset?>(null);

  // 操作履歴（元に戻す・やり直し）
  final List<_DiagramSnapshot> _undoStack = [];
  final List<_DiagramSnapshot> _redoStack = [];
  static const int _maxHistorySize = 50;

  // ドラッグ先のキャンバス領域を特定するためのキー
  final GlobalKey _dragTargetKey = GlobalKey();

  // グリッドスナップ機能
  bool _gridSnapEnabled = false;
  static const double _gridSize = 40.0;

  // 複数選択モード
  bool _selectionMode = false;
  // ⌘クリック・⌘A・⌘V で自動的に入った複数選択モードか。こちらは Mac の Finder と同じく、
  // 空白のクリックや修飾キーなしのクリックで普段の操作に戻る。
  // ツールバーのボタンで入ったときは false で、従来どおりクリックで選択を足し引きする。
  bool _selectionByModifier = false;
  final Set<int> _selectedNodeIds = {};
  Offset? _selectionRectStart;
  Offset? _selectionRectEnd;

  // クリップボード（コピー&ペースト用）
  List<GsnNode> _clipboard = [];
  List<GsnEdge> _clipboardEdges = [];

  // ★追加(折りたたみ): 折りたたまれているノードのID集合。
  // ここに入っているノードの子孫(横付け要素も含む)は非表示になる。
  // セッション内だけの表示状態として扱い、保存/読み込みの対象にはしない
  // （読み込んだ図は常に全展開の状態で始まる方が分かりやすいため）。
  final Set<int> _collapsedNodeIds = {};
  // ★追加(折りたたみ): onTapDownで捉えたローカル座標を、直後のonTapで折りたたみバッジの
  // 当たり判定に使うための一時保存（onTapは引数なしのため）。onTapを従来通りのシグネチャのまま
  // 維持し、位置情報だけonTapDownで追加取得する形にして、ジェスチャー認識の挙動を変えないようにする。
  Offset? _lastTapDownLocalPos;
  // ★追加(折りたたみ): バッジの描画サイズと当たり判定を1箇所で管理する
  // （両者がずれると「見えている場所を押しても反応しない」という状態になるため）。
  static const double _collapseBadgeInset = 2.0; // ノード左上からのオフセット
  static const double _collapseBadgeSize = 22.0; // 描画される円の直径

  // 折りたたみのバッジを出すか。下に子がある要素だけ。テンプレートの記号と
  // アーキテクチャ図の記号は子を持つ論証ではない（線は関係を表すだけ）ので出さない。
  bool _canCollapse(GsnNode node) =>
      !_nonArgumentTypes.contains(node.type) &&
      _edges.any((e) => e.fromId == node.id);
  // 当たり判定はノードの角(0,0)から、バッジの右下端 + 余白まで。押しやすさのため実際の円より広めに取る。
  static const double _collapseBadgeHitArea =
      _collapseBadgeInset + _collapseBadgeSize + 6.0;

  // エディタのアカウント（Firebase Authentication）。null ならログインしていない。
  // 図やCSVのクラウド保存（Firestore）に使う。
  User? _user;
  StreamSubscription<User?>? _authSub;

  // クラウド保存（図・CSV）を使えるか。ログインに加え、メールアドレスの確認が必要
  // （firestore.rules でも確認済みのアカウントしか読み書きできない）。
  bool get _cloudReady => _user != null && _user!.emailVerified;

  /// クラウド保存を使えない理由（使えるなら null）
  String? get _cloudBlockedReason {
    if (_user == null) return 'ログインしてください。';
    if (!_user!.emailVerified) {
      return 'メールアドレスの確認が済んでいません。アカウントボタンから確認してください。';
    }
    return null;
  }

  // アカウントに置く図・CSVの暗号化（鍵の解除状態を持つ）。使う前に _ensureUnlocked() を呼ぶ
  final CryptoService _crypto = CryptoService();
  // アカウント（Firestore）への図の保存・読み出し（暗号化して保存する）
  late final CloudDiagramService _cloudService = CloudDiagramService(_crypto);
  // ★追加(GSN v3 モジュール拡張): 評価のとき Away Goal を参照先の部分木に置き換えるか（既定は確かめるだけ）
  bool _inlineAwayGoals = false;
  // アカウント（Firestore）に置くCSV。FileListノードが参照する（暗号化して保存する）
  late final CloudCsvService _csvService = CloudCsvService(_crypto);
  // 評価実験のアンケート（回答は暗号化せず、研究者だけが読める）
  late final SurveyService _surveyService = SurveyService();
  // 研究者として登録されたアカウントか（回答の書き出しを出す）
  bool _isSurveyAdmin = false;
  // 直前に保存・読み込みした図の名前。次の保存ダイアログの初期値にする。
  String _cloudDiagramName = 'gsn';
  // 今編集しているアカウントの図（開いた・保存した図の名前）。「上書き保存」の保存先。
  // ローカルJSONの読み込み・リセット・アカウントの切り替えで外す（別の図を上書きしないように）。
  String? _openCloudName;

  Offset _snapToGrid(Offset pos) {
    if (!_gridSnapEnabled) return pos;
    return Offset(
      (pos.dx / _gridSize).round() * _gridSize,
      (pos.dy / _gridSize).round() * _gridSize,
    );
  }

  void _toggleSelectionMode() {
    setState(() {
      _selectionMode = !_selectionMode;
      _selectionByModifier = false;
      _selectedNodeIds.clear();
      _selectionRectStart = null;
      _selectionRectEnd = null;
    });
  }

  void _clearSelection() {
    setState(() {
      _selectedNodeIds.clear();
      _selectionRectStart = null;
      _selectionRectEnd = null;
    });
  }

  // ★追加(折りたたみ): from→childrenのマップを作る共通ヘルパー（_autoLayout内のものと同じ考え方）
  Map<int, List<int>> _buildChildrenMap() {
    final map = <int, List<int>>{for (final n in _nodes) n.id: []};
    for (final e in _edges) {
      map[e.fromId]?.add(e.toId);
    }
    return map;
  }

  // ★追加(折りたたみ): _collapsedNodeIdsに基づき、非表示にすべきノードID集合を計算する。
  // 畳んだノードの子孫(横付け要素含む)を再帰的にすべて辿る。
  Set<int> _computeHiddenNodeIds() {
    if (_collapsedNodeIds.isEmpty) return const {};
    final childrenMap = _buildChildrenMap();
    final hidden = <int>{};
    void hideDescendants(int nid) {
      for (final cid in childrenMap[nid] ?? []) {
        if (hidden.add(cid)) hideDescendants(cid);
      }
    }
    for (final cid in _collapsedNodeIds) {
      hideDescendants(cid);
    }
    return hidden;
  }

  // ★追加(折りたたみ): 指定ノード配下の子孫の総数（折りたたみ時のバッジ表示用）
  int _countDescendants(int nodeId) {
    final childrenMap = _buildChildrenMap();
    final seen = <int>{};
    void visit(int nid) {
      for (final cid in childrenMap[nid] ?? []) {
        if (seen.add(cid)) visit(cid);
      }
    }
    visit(nodeId);
    return seen.length;
  }

  // ★追加(折りたたみ): 折りたたみ状態をトグルする。レイアウトの保存対象ではないため
  // _saveToLocalStorage()は呼ばない（表示だけの一時的な状態のため）。
  void _toggleCollapse(int nodeId) {
    setState(() {
      if (_collapsedNodeIds.contains(nodeId)) {
        _collapsedNodeIds.remove(nodeId);
      } else {
        _collapsedNodeIds.add(nodeId);
      }
    });
  }

  void _copySelected() {
    if (_selectedNodeIds.isEmpty) return;
    final selected = _nodes.where((n) => _selectedNodeIds.contains(n.id)).toList();
    _clipboard = selected
        .map((n) => n.copy())
        .toList();
    // 選択ノード間のエッジも保持
    _clipboardEdges = _edges
        .where((e) =>
            _selectedNodeIds.contains(e.fromId) &&
            _selectedNodeIds.contains(e.toId))
        .map((e) => e.copyWith())
        .toList();
    setState(() {});
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('${selected.length}個のノードをコピーしました')),
    );
  }

  void _pasteClipboard() {
    if (_clipboard.isEmpty) return;
    _saveToHistory();
    // 旧ID → 新IDの対応表
    final idMap = <int, int>{};
    final newNodes = <GsnNode>[];
    for (final n in _clipboard) {
      final newId = _nodeCounter++;
      idMap[n.id] = newId;
      newNodes.add(n.copy(id: newId, position: n.position + const Offset(40, 40)));
    }
    final newEdges = _clipboardEdges
        .map((e) => e.copyWith(fromId: idMap[e.fromId]!, toId: idMap[e.toId]!))
        .toList();
    setState(() {
      _nodes.addAll(newNodes);
      _edges.addAll(newEdges);
      // ペースト後は新ノードを選択状態にする
      _selectedNodeIds
        ..clear()
        ..addAll(newNodes.map((n) => n.id));
    });
    _saveToLocalStorage();
  }

  void _deleteSelected() {
    if (_selectedNodeIds.isEmpty) return;
    _saveToHistory();
    setState(() {
      _nodes.removeWhere((n) => _selectedNodeIds.contains(n.id));
      _edges.removeWhere((e) =>
          _selectedNodeIds.contains(e.fromId) ||
          _selectedNodeIds.contains(e.toId));
      _selectedNodeIds.clear();
    });
    _saveToLocalStorage();
  }

  static const double _minW = 60;
  static const double _minH = 40;
  static const double _maxW = 800;
  static const double _maxH = 600;

  @override
  void initState() {
    super.initState();
    // 前回の編集内容（自動保存）は、すぐにブラウザから消したうえで「復元」を選べるようにする。
    // 共有のパソコンで別の人に見られないよう、黙って開くことはしない。
    _offerRestore();
    // 評価用の Python を裏で読み込んでおく（Web Worker で動くので画面は固まらない）
    BrowserEval.preload();
    // ログイン状態は Firebase がブラウザに保持しており、再読み込み後も自動で復元されて通知が来る。
    // userChanges() はメールアドレスの確認状態が更新されたとき（reload 後）にも通知される。
    _authSub = FirebaseAuth.instance.userChanges().listen((user) {
      if (mounted) {
        setState(() {
          // 別のアカウントに切り替わったら、前のアカウントの図の名前は引き継がない
          if (user?.uid != _user?.uid) {
            _cloudDiagramName = 'gsn';
            _openCloudName = null;
            // ログアウト・別のアカウントへの切り替えでは、前のアカウントの鍵を忘れる
            _crypto.lock();
            _isSurveyAdmin = false;
          }
          _user = user;
        });
        _checkSurveyAdmin(user);
      }
    });
  }

  @override
  void dispose() {
    _authSub?.cancel();
    _connectPreviewEnd.dispose();
    super.dispose();
  }

  Future<void> _clearLocalStorage() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('gsn_editor_data');
  }

  // エディタの状態は変更せず、評価結果を別ダイアログで表示する（非破壊的）。
  // 編集中の図を上書きしないため、GsnResultViewer をダイアログとして開く設計。
  Future<void> _evaluateGsn() async {
    // 別の図を参照する要素があるときは、結果の画面で「確かめるだけ」と「差し込んで評価」を
    // 切り替えられるようにする。最初はツールバーの ▼ で選んでいる方で評価する。
    final usesModules = _nodes.any(_refersToModule);
    final inline = usesModules && _inlineAwayGoals;
    final result = await _runEvaluation(inline: inline);
    if (result == null || !mounted) return;
    showDialog(
      context: context,
      builder: (context) => GsnResultViewer(
        nodes: result.nodes,
        edges: result.edges,
        inlined: usesModules ? inline : null,
        onEvaluate: usesModules ? (inline) => _runEvaluation(inline: inline) : null,
      ),
    );
  }

  // 今の図を評価して、評価結果の図を返す。失敗したときはエラーを表示して null を返す。
  // [inline] が true なら、Away 要素と Module Reference を参照先の部分に置き換えてから評価する。
  Future<ModuleGraph?> _runEvaluation({required bool inline}) async {
    // ★追加(GSN v3 モジュール拡張): Away Goal の参照先（アカウントに保存した図）を読む準備。
    // ログインしていない・鍵の解除をやめた場合、確認だけなら「未確認」として評価は続ける。
    final usesModules = _nodes.any(_refersToModule);
    ModuleResolver? resolver;
    if (usesModules && _cloudBlockedReason == null && await _ensureUnlocked()) {
      resolver = ModuleResolver.cloud(_cloudService);
    }
    // テンプレートの記号とアーキテクチャ図の記号は論証の一部ではないので評価に送らない
    final skip = {
      for (final n in _nodes)
        if (_nonArgumentTypes.contains(n.type)) n.id
    };
    var evalNodes = [
      for (final n in _nodes)
        if (!skip.contains(n.id)) n
    ];
    var evalEdges = [
      for (final e in _edges)
        if (!skip.contains(e.fromId) && !skip.contains(e.toId)) e
    ];
    if (evalNodes.isEmpty) {
      _showErrorDialog('評価できる論証の要素がありません。');
      return null;
    }
    if (usesModules && inline) {
      if (resolver == null) {
        _showErrorDialog('Away 要素に参照先を差し込んで評価するには、ログインして暗号化を解除してください。\n'
            '${_cloudBlockedReason ?? ''}');
        return null;
      }
      try {
        final merged = await resolver.inlineAll(evalNodes, evalEdges);
        evalNodes = merged.nodes;
        evalEdges = merged.edges;
      } catch (e) {
        _showErrorDialog('Away 要素の参照先を読み込めませんでした: $e');
        return null;
      }
    }

    // Record の線は、評価側が知っている RecordLabel / RecordAccess の要素に戻して送る
    final noKey = recordEdgesWithoutKey(evalEdges);
    if (noKey > 0) {
      _showErrorDialog('キー名が空の Record の線が $noKey 本あります。線をクリックしてキー名を書いてください。');
      return null;
    }
    final expanded = expandRecordEdges(evalNodes, evalEdges);
    evalNodes = expanded.nodes;
    evalEdges = expanded.edges;

    // 送信データ作成
    final Map<String, Object> requestData = {
      "nodes": evalNodes.map((n) => {
        "id": n.id,
        "gsn_type": GsnNode._gsnTypeName(n.type),
        "description": n.label,
        "position_x": n.position.dx,
        "position_y": n.position.dy,
        "width": n.width,
        "height": n.height,
        if (n.module.isNotEmpty) "module": n.module,
        if (n.undeveloped) "undeveloped": true,
        if (n.inlinedFrom.isNotEmpty) "inlined_from": n.inlinedFrom,
      }).toList(),
      "edges": evalEdges.map((e) => {"from": e.fromId, "to": e.toId}).toList(),
    };

    // FileListノードが使うCSVは、アカウントから中身を読んで図と一緒に送る
    // （ブラウザ内の評価用Pythonにはファイルとして置かず、中身を直接渡す）。
    final csvNames = evalNodes
        .where((n) => n.type == GsnNodeType.fileList)
        .map((n) => n.label.trim())
        .toSet();
    if (csvNames.isNotEmpty) {
      if (_cloudBlockedReason != null) {
        _showErrorDialog('CSVファイルを使う図の評価には、ログインとメールアドレスの確認が必要です。\n'
            '$_cloudBlockedReason');
        return null;
      }
      if (!await _ensureUnlocked()) return null;
      try {
        final contents = await _csvService.loadContents(csvNames);
        final missing = csvNames.where((n) => !contents.containsKey(n)).toList();
        if (missing.isNotEmpty) {
          _showErrorDialog('次のCSVファイルがアカウントにありません。'
              'アップロードしてから評価してください。\n${missing.join('\n')}');
          return null;
        }
        requestData["csv_files"] = contents;
      } catch (e) {
        _showErrorDialog('CSVファイルの読み込みに失敗しました: $e');
        return null;
      }
    }

    // ブラウザ内（Pyodide）で評価する
    final Map<String, dynamic> result;
    try {
      final r = await BrowserEval.evaluate(jsonEncode(requestData));
      debugPrint('ブラウザ内評価: ${r.evalMs.toStringAsFixed(1)} ms');
      if (r.body['error'] != null) {
        _showErrorDialog("評価エラー: ${r.body['error']}");
        return null;
      }
      result = r.body;
    } catch (e) {
      _showErrorDialog("評価の準備に失敗しました。ページを再読み込みしてもう一度お試しください。\n$e");
      return null;
    }

    // ★ここが変更点: メイン変数は更新せず、一時的なリストを作成
    final List<dynamic> nodeData = result['nodes'] ?? [];
    final List<GsnNode> resultNodes = nodeData
        .map((data) => GsnNode.fromJson(data))
        .toList();

    final List<dynamic> edgeData = result['edges'] ?? [];
    final List<GsnEdge> resultEdges = edgeData
      .map((data) => GsnEdge.fromJson(data))
      .toList();
    // 評価できずに元の図が返ってきたときなど、結果に残った Record の要素も線で見せる
    absorbRecordNodes(resultNodes, resultEdges);

    // ★追加(GSN v3 モジュール拡張): 評価結果に残った Away Goal の参照先を確かめる。
    // {X} が置き換わったあとの文面で照合したいので、評価の後に行う。
    for (final n in resultNodes) {
      if (_refersToModule(n)) n.awayStatus = AwayStatus.notChecked;
    }
    if (resolver != null) {
      try {
        await resolver.check(resultNodes);
      } catch (e) {
        debugPrint('Away 要素の参照先を確かめられませんでした: $e');
      }
    }
    return ModuleGraph(resultNodes, resultEdges);

  }
// エラーを表示するための共通関数
  void _showErrorDialog(String message) {
    if (!mounted) return; // 画面が存在しない場合は何もしない

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text("エラー"),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text("OK"),
          ),
        ],
      ),
    );
  }

  // 保存する図の中身（ローカルの JSON 保存・アカウント・自動保存で共通）
  Map<String, Object> _diagramData() => {
        'nodes': _nodes.map((n) => n.toJson()).toList(),
        'edges': _edges.map((e) => e.toJson()).toList(),
        'nodeCounter': _nodeCounter,
        if (_diagramInfo.toJson() != null) 'diagram': _diagramInfo.toJson()!,
      };

  Future<void> _saveToLocalStorage() async {
    final prefs = await SharedPreferences.getInstance();
    final jsonString = jsonEncode(_diagramData());
    await prefs.setString('gsn_editor_data', jsonString);
  }

  //図を一括で削除
  Future<void> _confirmClearDiagram() async {
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('図の全削除'),
        content: const Text('現在表示されているすべてのノードとエッジを削除し、エディタをリセットします。よろしいですか？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('キャンセル')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('すべて削除'),
          ),
        ],
      ),
    );

    if (result == true) {
      _saveToHistory();
      setState(() {
        _nodes.clear();
        _edges.clear();
        _diagramInfo = DiagramInfo();
        _nodeCounter = 0;
        _connecting = null;
        _deleteMode = false;
        _openCloudName = null;
      });
      _saveToLocalStorage();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('図がリセットされました。')),
      );
    }
  }

  // 起動したとき、前回の自動保存が残っていれば「復元」ボタン付きの通知を出す
  Future<void> _offerRestore() async {
    String? saved;
    try {
      final prefs = await SharedPreferences.getInstance();
      saved = prefs.getString('gsn_editor_data');
    } catch (_) {}
    await _clearLocalStorage();
    if (saved == null || !mounted) return;
    final int count;
    try {
      count = (jsonDecode(saved)['nodes'] as List).length;
    } catch (_) {
      return;
    }
    if (count == 0) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        duration: const Duration(seconds: 15),
        content: Text('前回の編集内容（要素 $count 個）が残っています。'),
        action: SnackBarAction(
          label: '復元',
          onPressed: () {
            // 復元したあとに何か描いていたら、元に戻すで戻れるようにする
            if (_nodes.isNotEmpty) _saveToHistory();
            _restoreDiagram(saved!);
            _saveToLocalStorage();
          },
        ),
      ));
    });
  }

  void _restoreDiagram(String jsonString) {
    try {
      final data = jsonDecode(jsonString);
      setState(() {
        _nodes.clear();
        _edges.clear();
        _nodes.addAll(
            (data['nodes'] as List).map((n) => GsnNode.fromJson(n)));
        _edges.addAll(
            (data['edges'] as List).map((e) => GsnEdge.fromJson(e)));
        _absorbUndevelopedNodes(_nodes, _edges);
        absorbRecordNodes(_nodes, _edges);
        _nodeCounter = data['nodeCounter'] ??
            (_nodes.isEmpty ? 0 : _nodes.map((n) => n.id).reduce(max) + 1);
        _diagramInfo = DiagramInfo.fromJson(data['diagram']);
      });
    } catch (e) {
      debugPrint("データの読み込みに失敗しました: $e");
    }
  }

  // 現在の状態をUndoスタックに保存（新しい操作前に呼ぶ）
  void _saveToHistory() {
    _undoStack.add(_DiagramSnapshot.capture(_nodes, _edges, _nodeCounter));
    if (_undoStack.length > _maxHistorySize) _undoStack.removeAt(0);
    _redoStack.clear();
  }

  void _undo() {
    if (_undoStack.isEmpty) return;
    _redoStack.add(_DiagramSnapshot.capture(_nodes, _edges, _nodeCounter));
    final snap = _undoStack.removeLast();
    _applySnapshot(snap);
  }

  void _redo() {
    if (_redoStack.isEmpty) return;
    _undoStack.add(_DiagramSnapshot.capture(_nodes, _edges, _nodeCounter));
    final snap = _redoStack.removeLast();
    _applySnapshot(snap);
  }

  void _applySnapshot(_DiagramSnapshot snap) {
    setState(() {
      _nodes.clear();
      _nodes.addAll(snap.nodes);
      _edges.clear();
      _edges.addAll(snap.edges);
      _nodeCounter = snap.nodeCounter;
      _connecting = null;
    });
    _saveToLocalStorage();
  }

  void _autoLayout() {
    if (_nodes.isEmpty) return;
    _saveToHistory();

    const double xGap = 20.0;
    const double ySpacing = 160.0;
    const double margin = 50.0;
    const double ctxSideGap = 40.0;

    final nodeMap = {for (final n in _nodes) n.id: n};

    // 子リスト構築
    final childrenMap = <int, List<int>>{for (final n in _nodes) n.id: []};
    final hasParent = <int>{};
    for (final e in _edges) {
      childrenMap[e.fromId]?.add(e.toId);
      hasParent.add(e.toId);
    }

    // ★追加(折りたたみ): 畳まれているノードは、以降のレイアウト計算では
    // 子を持たない葉ノードとして扱う（隠れているのに裏でスペースを確保し続けるのを防ぐ）。
    for (final cid in _collapsedNodeIds) {
      childrenMap[cid] = [];
    }

    final roots = _nodes.where((n) => !hasParent.contains(n.id)).map((n) => n.id).toList();

    List<int> ctxSplit(int nid, bool left) {
      // ★変更(Defeater): 従来はContext等(_sideAttachedTypes)のみを横バケットに振り分けていたが、
      // Defeaterも「親の横に付く」点は同じなので_allSideTypesで判定する。
      final ctxChildren = (childrenMap[nid] ?? [])
          .where((c) => _allSideTypes.contains(nodeMap[c]?.type))
          .toList();
      final half = ctxChildren.length ~/ 2;
      return left ? ctxChildren.sublist(0, half) : ctxChildren.sublist(half);
    }

    // ★追加(PGSN v0.0.4): 横付けノードが横方向に占める幅。Defeater自身にもDefeater（反証への反証）が
    // 付き得るので、その分を外側へ再帰的に足す。
    double sideWidth(int cid) {
      var w = nodeMap[cid]!.width;
      if (_expandableSideTypes.contains(nodeMap[cid]!.type)) {
        final nested = (childrenMap[cid] ?? [])
            .where((c) => _allSideTypes.contains(nodeMap[c]?.type))
            .toList();
        if (nested.isNotEmpty) {
          w += ctxSideGap + nested.map(sideWidth).reduce((a, b) => a > b ? a : b);
        }
      }
      return w;
    }

    // ★既知の制限: Defeaterの下に展開される反論(Rebuttal)チェーンがDefeater本体より横に広い場合、
    // その分は幅計算に反映されない（入れ子のDefeaterによる横方向の広がりはsideWidthで反映する）。
    // 横付けノードを親の箱のすぐ隣に置けるか。Context/Assumption/Justification は親と同じ段にしか
    // 場所を取らないので、隣に置いても子孫（下の段）とはぶつからない。積んだ高さが下の段に届くとき、と、
    // 下に反論の枝を伸ばす Defeater があるときは、これまでどおり親の部分木全体の外側に置く。
    // 評価側（flask の build_gsn.py _layout_tree）と同じ規則。
    bool isAdjacent(List<int> sideIds) {
      if (sideIds.isEmpty) return false;
      if (sideIds.any((c) => _expandableSideTypes.contains(nodeMap[c]!.type))) return false;
      final stackHeight = sideIds.fold(0.0, (h, c) => h + nodeMap[c]!.height + 10) - 10;
      return stackHeight <= ySpacing - 20;
    }

    // 横付けノードが箱の端から横へ張り出す幅（隙間を含む）
    double sideReach(List<int> sideIds) =>
        sideIds.map(sideWidth).reduce((a, b) => a > b ? a : b) + ctxSideGap;

    // 部分木全体の外側に置く横付けノードの幅。隣に置くものは baseHalfLeft/Right に含める
    double ctxExtraLeft(int nid) {
      final leftCtxs = ctxSplit(nid, true);
      if (leftCtxs.isEmpty || isAdjacent(leftCtxs)) return 0.0;
      return sideReach(leftCtxs);
    }

    double ctxExtraRight(int nid) {
      final rightCtxs = ctxSplit(nid, false);
      if (rightCtxs.isEmpty || isAdjacent(rightCtxs)) return 0.0;
      return sideReach(rightCtxs);
    }

    // ★変更(重なり修正): 以前は「サブツリー幅」という単一の値で持ち、base領域が中心から左右対称に
    // 広がる前提で計算していた。しかし子が1つのとき（縦揃えのため）子の本体中心を親の中心に合わせると、
    // 子の横付け要素が片側にしか無い場合にbase領域は左右非対称になる。この非対称を単一の幅で表せず、
    // 「親が確保したつもりの右端」より実際の子サブツリーが右にはみ出し、
    // 親自身の横付け要素（Defeaterとその反論チェーン）と衝突していた。
    // そこで中心からの張り出しを左右別々(baseHalfLeft/baseHalfRight)に保持する。
    final baseHalfLeft = <int, double>{};
    final baseHalfRight = <int, double>{};

    // 接続点（親からの線がつながる所）から箱の左端・右端までの幅。place() はこの接続点を基準に置く。
    // Lambda: T字バー(left+width*0.125)、Application: 縦線(left+width*0.2)、その他: 中央
    const double lambdaTBarRatio = 0.125;
    const double appLineRatio = 0.2;
    double connectOffset(GsnNode n) => n.type == GsnNodeType.lambda
        ? n.width * lambdaTBarRatio
        : n.type == GsnNodeType.application
            ? n.width * appLineRatio
            : n.width / 2;
    double boxLeft(int nid) => connectOffset(nodeMap[nid]!);
    double boxRight(int nid) => nodeMap[nid]!.width - connectOffset(nodeMap[nid]!);

    // Map/Application は、関数の子を接続点の真下に、引数の子（CSV・List・Record など）をその右に並べる
    const mapFunctionTypes = {GsnNodeType.lambda, GsnNodeType.application, GsnNodeType.x};
    bool isMapLike(int nid) =>
        nodeMap[nid]!.type == GsnNodeType.map || nodeMap[nid]!.type == GsnNodeType.application;
    List<int> funcChildrenOf(int nid) => (childrenMap[nid] ?? [])
        .where((c) => mapFunctionTypes.contains(nodeMap[c]?.type))
        .toList();
    List<int> argChildrenOf(int nid) => (childrenMap[nid] ?? [])
        .where((c) => !mapFunctionTypes.contains(nodeMap[c]?.type))
        .toList();

    // サブツリー全体の幅（横付け要素も含む）。兄弟を横に並べる際の間隔計算に使う。
    double subtreeWidth(int nid) =>
        ctxExtraLeft(nid) + baseHalfLeft[nid]! + baseHalfRight[nid]! + ctxExtraRight(nid);

    // Map/Application の接続点から、引数の子の並びの左端までの幅。関数の子の箱の右に並べる。
    // 引数の子が下に子を持つ（Record とその値など）ときは、関数の子の部分木とぶつからないよう、
    // 関数の子の部分木全体の右に並べる。
    double mapArgStart(int nid) {
      final funcs = funcChildrenOf(nid);
      if (funcs.isEmpty) return xGap;
      final f = funcs.first;
      final argsHaveChildren =
          argChildrenOf(nid).any((a) => (childrenMap[a] ?? []).isNotEmpty);
      final right = argsHaveChildren
          ? max(boxRight(f), baseHalfRight[f]! + ctxExtraRight(f))
          : boxRight(f);
      return right + xGap;
    }

    void computeExtents(int nid) {
      if (baseHalfLeft.containsKey(nid)) return;
      // Map/Application: 関数の子の部分木と、その右に並べる引数の子の部分木の両方を張り出しに入れる
      // （以前は普通の子と同じに数えていたので、右に並ぶ CSV などが隣の枝に重なっていた）
      if (isMapLike(nid)) {
        // 先に印を付けて、循環した図でも止まるようにする
        baseHalfLeft[nid] = boxLeft(nid);
        baseHalfRight[nid] = boxRight(nid);
        double hl = boxLeft(nid), hr = boxRight(nid);
        final funcs = funcChildrenOf(nid);
        if (funcs.isNotEmpty) {
          final f = funcs.first;
          computeExtents(f);
          hl = max(hl, baseHalfLeft[f]! + ctxExtraLeft(f));
          hr = max(hr, baseHalfRight[f]! + ctxExtraRight(f));
        }
        final args = argChildrenOf(nid);
        for (final a in args) {
          computeExtents(a);
        }
        if (args.isNotEmpty) {
          final total = args.fold(0.0, (sum, a) => sum + subtreeWidth(a)) +
              xGap * (args.length - 1);
          hr = max(hr, mapArgStart(nid) + total);
        }
        baseHalfLeft[nid] = hl;
        baseHalfRight[nid] = hr;
        return;
      }
      final nonCtx = (childrenMap[nid] ?? [])
          .where((c) => !_allSideTypes.contains(nodeMap[c]?.type))
          .toList();
      final halfL = boxLeft(nid);
      final halfR = boxRight(nid);
      double hl, hr;
      if (nonCtx.isEmpty) {
        hl = halfL;
        hr = halfR;
      } else if (nonCtx.length == 1) {
        // 子が1つ: 子の本体中心を親の中心に合わせるため、張り出しは子の張り出しをそのまま引き継ぐ
        final c = nonCtx.first;
        computeExtents(c);
        final l = baseHalfLeft[c]! + ctxExtraLeft(c);
        final r = baseHalfRight[c]! + ctxExtraRight(c);
        hl = max(halfL, l);
        hr = max(halfR, r);
      } else {
        // 子が複数: 横並びの総幅を中心に振り分けるので左右対称になる
        for (final c in nonCtx) {
          computeExtents(c);
        }
        final total = nonCtx.fold(0.0, (sum, c) => sum + subtreeWidth(c)) +
            xGap * (nonCtx.length - 1);
        hl = max(halfL, total / 2);
        hr = max(halfR, total / 2);
      }
      // 隣に置く横付けノードは親と同じ段に場所を取るので、その段の張り出しと子孫の張り出しの大きい方
      final leftCtxs = ctxSplit(nid, true);
      final rightCtxs = ctxSplit(nid, false);
      if (isAdjacent(leftCtxs)) hl = max(hl, halfL + sideReach(leftCtxs));
      if (isAdjacent(rightCtxs)) hr = max(hr, halfR + sideReach(rightCtxs));
      baseHalfLeft[nid] = hl;
      baseHalfRight[nid] = hr;
    }

    for (final n in _nodes) {
      computeExtents(n.id);
    }

    final placedNodes = <int>{};

    // ★追加(Defeater): placeChildrenBelow()とplace()は互いを呼び合う（相互再帰）ため、
    // Dartのローカル関数は前方参照できない制約を回避するべく、先にplaceを変数として宣言しておく。
    // ★変更(重なり修正): 第2引数は「サブツリーの左端」ではなく「ノード本体の中心X」。
    late void Function(int nid, double centerX, int depth) place;

    // ★追加(Defeater): 「中心線centerXの下に、通常の子ノード群を横並びの中央揃えで展開する」処理。
    // 通常のGoal直下の子だけでなく、Defeater自身の下に伸びる反論(Rebuttal)チェーンにも使い回す。
    void placeChildrenBelow(int parentNid, double centerX, int childDepth) {
      final children = (childrenMap[parentNid] ?? [])
          .where((c) => !_allSideTypes.contains(nodeMap[c]?.type))
          .toList();
      if (children.isEmpty) return;

      // 子が1つだけの場合、その子の本体中心を親の中心にそのまま合わせる（Goal/Strategyの縦揃え）。
      if (children.length == 1) {
        final cid = children.first;
        if (!placedNodes.contains(cid)) {
          placedNodes.add(cid);
          place(cid, centerX, childDepth);
        }
        return;
      }

      // 子が複数: サブツリー幅の合計を親の中心に振り分けて横並びにする
      final childrenTotal = children.fold(0.0, (sum, c) => sum + subtreeWidth(c)) +
          xGap * (children.length - 1);
      double cursor = centerX - childrenTotal / 2;
      for (final cid in children) {
        if (!placedNodes.contains(cid)) {
          placedNodes.add(cid);
          // cursorはサブツリーの左端。そこから左側の横付け要素分と本体の左張り出し分を進めた位置が本体中心。
          place(cid, cursor + ctxExtraLeft(cid) + baseHalfLeft[cid]!, childDepth);
        }
        cursor += subtreeWidth(cid) + xGap;
      }
    }

    // edgeXの外側（toLeftなら左、そうでなければ右）へ横付けノードを縦に積む。
    // Defeaterは横に付けた上で、その真下に反論(Rebuttal)チェーンを中央揃えで展開し、
    // ★追加(PGSN v0.0.4): 反証への反証（入れ子のDefeater）を同じ向きのさらに外側へ付ける。
    void placeSideNodes(List<int> sideIds, double edgeX, double topY, int depth, bool toLeft) {
      for (int i = 0; i < sideIds.length; i++) {
        final cid = sideIds[i];
        placedNodes.add(cid);
        final cn = nodeMap[cid]!;
        cn.position = Offset(
            toLeft ? edgeX - ctxSideGap - cn.width : edgeX + ctxSideGap,
            topY + i * (cn.height + 10));
        if (_expandableSideTypes.contains(cn.type)) {
          placeChildrenBelow(cid, cn.position.dx + cn.width / 2, depth + 1);
          final outerEdge = toLeft ? cn.position.dx : cn.position.dx + cn.width;
          placeSideNodes(ctxSplit(cid, true) + ctxSplit(cid, false), outerEdge,
              cn.position.dy, depth, toLeft);
        }
      }
    }

    place = (int nid, double baseCenter, int depth) {
      final node = nodeMap[nid]!;

      // 接続点がbaseCenterに揃うようノード種別ごとにオフセットを調整（connectOffset）
      node.position = Offset(baseCenter - connectOffset(node), margin + depth * ySpacing);

      // Map/Applicationノード：関数子を接続点直下、引数子を関数子の右に横並び
      if (isMapLike(nid)) {
        final childY = margin + (depth + 1) * ySpacing;

        // 接続点のX座標: Map/Application共にbaseCenter（各ノードはposition調整済み）
        final double funcX = baseCenter;

        for (final cid in funcChildrenOf(nid)) {
          if (!placedNodes.contains(cid)) {
            placedNodes.add(cid);
            final cn = nodeMap[cid]!;
            // ★変更(重なり修正): place()は中心X基準になったのでfuncXをそのまま渡す
            // （直後にcn.positionを上書きするので、この呼び出しは主に子孫を配置するためのもの）
            place(cid, funcX, depth + 1);
            cn.position = Offset(funcX - connectOffset(cn), childY);
          }
        }

        // 引数子を関数子の右に横並び。引数子の下の子（Record の値など）も、その真下に置く
        // （computeExtents の Map/Application の張り出しと同じ並べ方）
        double cursor = funcX + mapArgStart(nid);
        for (final cid in argChildrenOf(nid)) {
          if (!placedNodes.contains(cid)) {
            placedNodes.add(cid);
            place(cid, cursor + ctxExtraLeft(cid) + baseHalfLeft[cid]!, depth + 1);
          }
          cursor += subtreeWidth(cid) + xGap;
        }
        return;
      }

      // ★変更(Defeater): 直書きだったループをplaceChildrenBelow()呼び出しに置き換え（挙動は従来と同一）
      placeChildrenBelow(nid, baseCenter, depth + 1);

      // 横付け要素は親の箱のすぐ隣に置く。置けないとき（isAdjacent）は「本体+その子孫が実際に占める
      // 領域」の外側に置く。左右の張り出しは非対称になりうるので、baseHalfLeft/baseHalfRightを使う。
      final leftCtxs = ctxSplit(nid, true);
      final rightCtxs = ctxSplit(nid, false);
      final contentLeftEdge =
          isAdjacent(leftCtxs) ? node.position.dx : baseCenter - baseHalfLeft[nid]!;
      final contentRightEdge = isAdjacent(rightCtxs)
          ? node.position.dx + node.width
          : baseCenter + baseHalfRight[nid]!;

      placeSideNodes(leftCtxs, contentLeftEdge, node.position.dy, depth, true);
      placeSideNodes(rightCtxs, contentRightEdge, node.position.dy, depth, false);
    };

    // GoalノードのルートをPGSNノードより先に配置する
    const gsnRootTypes = {GsnNodeType.goal};
    final sortedRoots = [
      ...roots.where((id) => gsnRootTypes.contains(nodeMap[id]!.type)),
      ...roots.where((id) => !gsnRootTypes.contains(nodeMap[id]!.type)),
    ];

    void placeSafe(int nid, double centerX, int depth) {
      if (placedNodes.contains(nid)) return;
      placedNodes.add(nid);
      place(nid, centerX, depth);
    }

    // ★変更(重なり修正): cursorは各ルートのサブツリー左端。place()には本体中心を渡す。
    double cursor = margin;
    for (final rid in sortedRoots) {
      placeSafe(rid, cursor + ctxExtraLeft(rid) + baseHalfLeft[rid]!, 0);
      cursor += subtreeWidth(rid) + xGap * 2;
    }

    // 負座標補正
    if (_nodes.isNotEmpty) {
      final minX = _nodes.map((n) => n.position.dx).reduce((a, b) => a < b ? a : b);
      if (minX < margin) {
        final shift = margin - minX;
        for (final n in _nodes) {
          n.position = Offset(n.position.dx + shift, n.position.dy);
        }
      }
    }

    setState(() {});
    _saveToLocalStorage();
  }

  // 新しく置く要素の大きさ
  static Size _initialSize(GsnNodeType type) => switch (type) {
        // モジュール名と説明を両方書くので少し大きめにする
        GsnNodeType.moduleReference ||
        GsnNodeType.contractReference ||
        GsnNodeType.archModule ||
        GsnNodeType.archContract =>
          const Size(160, 80),
        GsnNodeType.instantiationData => const Size(150, 70),
        _ => const Size(100, 60),
      };

  void _addNode(GsnNodeType type, Offset position) {
    // 契約モジュールは他のモジュールの論証全体を参照しない（1:4.2 表 1:4-1）
    if (_diagramInfo.isContract && _wholeModuleReferenceTypes.contains(type)) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(
            content: Text('契約モジュールには ${GsnNode._displayName(type)} を置けません。')));
      return;
    }
    final size = _initialSize(type);
    _saveToHistory();
    setState(() {
      _nodes.add(GsnNode(
        id: _nodeCounter++,
        type: type,
        position: _snapToGrid(position),
        width: size.width,
        height: size.height,
        label: (type == GsnNodeType.record ||
                              type == GsnNodeType.x ||
                              type == GsnNodeType.undeveloped)
                              ? null
                              : "",
      ));
    });
    _saveToLocalStorage();
  }

  Widget _toolbarDivider() =>
      const SizedBox(height: 24, child: VerticalDivider(width: 16));

  PopupMenuEntry<VoidCallback> _menuHeader(String label) => PopupMenuItem(
        enabled: false,
        height: 28,
        child: Text(label, style: const TextStyle(fontSize: 12, color: Colors.black54)),
      );

  PopupMenuEntry<VoidCallback> _menuItem(
    IconData icon,
    String label,
    VoidCallback? action, {
    Color? color,
  }) =>
      PopupMenuItem(
        value: action,
        enabled: action != null,
        height: 40,
        child: Row(
          children: [
            Icon(icon, size: 20, color: color),
            const SizedBox(width: 12),
            Flexible(child: Text(label, style: TextStyle(color: color))),
          ],
        ),
      );

  // 開く・保存・書き出し・CSV など、毎回は使わない操作をまとめたメニュー
  Widget _buildFileMenu() {
    return PopupMenuButton<VoidCallback>(
      tooltip: 'ファイル',
      onSelected: (action) => action(),
      itemBuilder: (context) => [
        if (_cloudReady) ...[
          _menuHeader('アカウント'),
          _menuItem(Icons.folder_special, '開く', _openFromCloud),
          _menuItem(Icons.save, '上書き保存',
              _openCloudName == null ? null : _overwriteCloud),
          _menuItem(Icons.save_as, '名前を付けて保存', _saveToCloud),
          const PopupMenuDivider(),
        ],
        _menuHeader('ローカル'),
        _menuItem(Icons.folder_open, 'JSON 読み込み', _importJson),
        _menuItem(Icons.save_alt, 'JSON 保存', _exportJson),
        _menuItem(Icons.picture_as_pdf, 'PDF 保存', _nodes.isEmpty ? null : _exportPdf),
        const PopupMenuDivider(),
        _menuHeader('図'),
        _menuItem(Icons.tune, _diagramInfo.isContract ? '図の設定（契約モジュール）' : '図の設定',
            _editDiagramSettings),
        _menuItem(Icons.view_list, 'モジュールインタフェース', _showModuleInterface),
        const PopupMenuDivider(),
        _menuHeader('CSV'),
        _menuItem(Icons.upload_file, 'アップロード', _uploadCsv),
        if (_cloudReady) _menuItem(Icons.table_chart_outlined, '管理', _openCsvManager),
        const PopupMenuDivider(),
        _menuItem(
          _gridSnapEnabled ? Icons.grid_on : Icons.grid_off,
          _gridSnapEnabled ? 'グリッド: オン' : 'グリッド: オフ',
          () => setState(() => _gridSnapEnabled = !_gridSnapEnabled),
        ),
        const PopupMenuDivider(),
        _menuHeader('アンケート'),
        _menuItem(Icons.rate_review_outlined, 'アンケートに答える', _answerSurvey),
        if (_isSurveyAdmin)
          _menuItem(Icons.download, '回答を CSV で書き出す', _exportSurveyResponses),
        const PopupMenuDivider(),
        _menuItem(Icons.clear_all, '図をすべて削除', _confirmClearDiagram, color: Colors.red),
      ],
      child: const Padding(
        padding: EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [Text('ファイル'), Icon(Icons.arrow_drop_down)],
        ),
      ),
    );
  }

  // 評価ボタンと、Away 要素を評価でどう扱うかの選択
  Widget _buildEvaluateButton() {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        FilledButton.icon(
          onPressed: _evaluateGsn,
          icon: const Icon(Icons.play_arrow),
          label: const Text('評価'),
        ),
        PopupMenuButton<bool>(
          tooltip: _inlineAwayGoals
              ? 'Away 要素：参照先を差し込んで評価する'
              : 'Away 要素：参照先を確かめるだけ',
          icon: Icon(
            Icons.arrow_drop_down,
            color: _inlineAwayGoals ? Colors.blue : null,
          ),
          onSelected: (inline) => setState(() => _inlineAwayGoals = inline),
          itemBuilder: (context) => [
            CheckedPopupMenuItem(
              value: false,
              checked: !_inlineAwayGoals,
              child: const Text('参照先を確かめるだけ'),
            ),
            CheckedPopupMenuItem(
              value: true,
              checked: _inlineAwayGoals,
              child: const Text('参照先を差し込んで評価'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildSelectionBar() {
    return Material(
      elevation: 4,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('${_selectedNodeIds.length} 個選択中'),
            const SizedBox(width: 8),
            TextButton.icon(
              onPressed: _selectedNodeIds.isNotEmpty ? _copySelected : null,
              icon: const Icon(Icons.copy),
              label: const Text('コピー'),
            ),
            TextButton.icon(
              onPressed: _clipboard.isNotEmpty ? _pasteClipboard : null,
              icon: const Icon(Icons.paste),
              label: const Text('貼り付け'),
            ),
            TextButton.icon(
              onPressed: _selectedNodeIds.isNotEmpty ? _deleteSelected : null,
              icon: const Icon(Icons.delete_sweep),
              label: const Text('削除'),
            ),
          ],
        ),
      ),
    );
  }

  void _toggleDeleteMode() {
    setState(() => _deleteMode = !_deleteMode);
  }

  // ★追加(接続キャンセル): 接続待ちを解除する。Esc・右クリック・空白クリックから呼ぶ。
  void _cancelConnecting() {
    if (_connecting == null) return;
    setState(() => _connecting = null);
    _connectPreviewEnd.value = null;
  }

  // 2タップでエッジ接続: 1回目でfrom（青くなる）を選択、2回目でtoを確定してエッジ追加。
  // 同じノードを2回タップするとキャンセル。
  // 接続待ちの解除はここ（同じノードを再タップ）のほか、Esc・右クリック・空白クリックでも行える。
  /// ⌘（Windows などでは Ctrl）を押しながらのクリックか。
  bool get _multiSelectKeyPressed {
    final k = HardwareKeyboard.instance;
    return k.isMetaPressed || k.isControlPressed;
  }

  /// ⌘クリックで、そのノードを選択に足す／選択から外す。
  /// 複数選択モードでなければ自動で入り、そのとき青く選んでいたノードも選択に含める。
  void _toggleNodeInSelection(GsnNode node) {
    final single = _connecting;
    _cancelConnecting();
    setState(() {
      if (!_selectionMode) {
        _selectionMode = true;
        _selectionByModifier = true;
        _selectedNodeIds.clear();
        if (single != null && single != node.id) _selectedNodeIds.add(single);
      }
      if (!_selectedNodeIds.remove(node.id)) _selectedNodeIds.add(node.id);
      // 自動で入ったモードで選択が空になったら、普段の操作に戻る
      if (_selectionByModifier && _selectedNodeIds.isEmpty) {
        _selectionMode = false;
        _selectionByModifier = false;
      }
    });
  }

  /// 自動で入った複数選択モードを抜けて、普段の操作に戻る。
  void _leaveModifierSelection() {
    setState(() {
      _selectionMode = false;
      _selectionByModifier = false;
      _selectedNodeIds.clear();
      _selectionRectStart = null;
      _selectionRectEnd = null;
    });
  }

  void _handleTapNode(GsnNode node) {
    if (_deleteMode) {
      _confirmDeleteNode(node);
    } else {
      if (_connecting == null) {
        setState(() => _connecting = node.id);
        // ★追加(接続プレビュー): 最初のホバーを待たずに線が出るよう、押した位置を初期値にする
        // （_lastTapDownLocalPos はノードローカル座標なので、位置を足してシーン座標に直す）。
        _connectPreviewEnd.value = node.position +
            (_lastTapDownLocalPos ?? Offset(node.width / 2, node.height / 2));
      } else if (_connecting != node.id) {
        final parent = _nodes.firstWhere((n) => n.id == _connecting);
        // つなぎ方のルールに合わない線は引かせない（評価で黙って捨てられるため）
        final blocked = connectionBlockedReason(parent, node, _edges,
            contractModule: _diagramInfo.isContract);
        if (blocked != null) {
          _cancelConnecting();
          ScaffoldMessenger.of(context)
            ..hideCurrentSnackBar()
            ..showSnackBar(SnackBar(content: Text(blocked)));
          return;
        }
        _saveToHistory();
        final edge = GsnEdge(_connecting!, node.id,
            recordLink: recordLinkForNewEdge(parent, node));
        setState(() {
          _edges.add(edge);
          _connecting = null;
        });
        _saveToLocalStorage();
        // Record から値への線にはキー名が要るので、すぐに聞く
        if (edge.recordLink == RecordLink.label) _editEdge(edge, justCreated: true);
      } else {
        setState(() => _connecting = null);
      }
    }
  }

  /// キーボードショートカットを実行する。何もしなかったときは false を返し、
  /// ブラウザ側の既定の動作に任せる。
  bool _runShortcut(EditorShortcut shortcut) {
    switch (shortcut) {
      case EditorShortcut.escape:
        // 接続待ち → 削除モード → 複数選択モード の順に、いま有効なものを 1 つ解除する
        if (_connecting != null) {
          _cancelConnecting();
        } else if (_deleteMode) {
          _toggleDeleteMode();
        } else if (_selectionMode) {
          _toggleSelectionMode();
        } else {
          return false;
        }
        return true;
      case EditorShortcut.delete:
        return _deleteByKey();
      case EditorShortcut.undo:
        if (_undoStack.isEmpty) return false;
        _cancelConnecting();
        _undo();
        return true;
      case EditorShortcut.redo:
        if (_redoStack.isEmpty) return false;
        _cancelConnecting();
        _redo();
        return true;
      case EditorShortcut.copy:
        if (!_selectionMode || _selectedNodeIds.isEmpty) return false;
        _copySelected();
        return true;
      case EditorShortcut.paste:
        if (_clipboard.isEmpty) return false;
        _cancelConnecting();
        // 貼り付けたノードが選択された状態で見えるよう、複数選択モードにする
        if (!_selectionMode) {
          setState(() {
            _selectionMode = true;
            _selectionByModifier = true;
          });
        }
        _pasteClipboard();
        return true;
      case EditorShortcut.selectAll:
        if (_nodes.isEmpty) return false;
        _cancelConnecting();
        final hidden = _computeHiddenNodeIds();
        setState(() {
          if (!_selectionMode) _selectionByModifier = true;
          _selectionMode = true;
          _deleteMode = false;
          _selectedNodeIds
            ..clear()
            ..addAll(_nodes.map((n) => n.id).where((id) => !hidden.contains(id)));
        });
        return true;
      case EditorShortcut.save:
        // ブラウザの「ページを保存」を出さないよう、常にこちらで受け取る
        if (!_cloudReady) {
          ScaffoldMessenger.of(context)
            ..hideCurrentSnackBar()
            ..showSnackBar(const SnackBar(
              content: Text('アカウントにログインすると、このキーで図を保存できます'),
            ));
        } else if (_openCloudName == null) {
          _saveToCloud();
        } else {
          _overwriteCloud();
        }
        return true;
    }
  }

  // Delete / Backspace キーで、複数選択中の選択か、光っているノードを確認なしで消す。
  // 消せるものがなければ false を返す。
  bool _deleteByKey() {
    final String message;
    if (_selectionMode && _selectedNodeIds.isNotEmpty) {
      message = '${_selectedNodeIds.length} 個のノードを削除しました';
      _deleteSelected();
    } else if (_connecting != null) {
      final id = _connecting!;
      final label = _nodes.firstWhere((n) => n.id == id).label;
      message = label.isEmpty ? 'ノードを削除しました' : '「$label」を削除しました';
      _saveToHistory();
      _cancelConnecting();
      setState(() {
        _nodes.removeWhere((n) => n.id == id);
        _edges.removeWhere((e) => e.fromId == id || e.toId == id);
      });
      _saveToLocalStorage();
    } else {
      return false;
    }
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(message),
        // 操作ボタン付きの表示は既定で消えないので、数秒で消えるように指定する
        persist: false,
        action: SnackBarAction(label: '元に戻す', onPressed: _undo),
      ));
    return true;
  }

  void _confirmDeleteNode(GsnNode node) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('ノード削除'),
        content: Text('「${node.label}」を削除しますか？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('キャンセル')),
          TextButton(
            onPressed: () {
              _saveToHistory();
              setState(() {
                _nodes.remove(node);
                _edges.removeWhere(
                    (e) => e.fromId == node.id || e.toId == node.id);
              });
              Navigator.pop(ctx);
              _saveToLocalStorage();
            },
            child: const Text('削除'),
          ),
        ],
      ),
    );
  }

  // 線をクリックしたとき: GSN v3 の Multiplicity / Optionality の印を付け外しし、削除もここから行う
  Future<void> _editEdge(GsnEdge edge, {bool justCreated = false}) async {
    final from = _nodes.where((n) => n.id == edge.fromId).firstOrNull;
    final to = _nodes.where((n) => n.id == edge.toId).firstOrNull;
    if (from == null || to == null) return;
    bool isGsn(GsnNode n) =>
        _gsnElementTypes.contains(n.type) ||
        _wholeModuleReferenceTypes.contains(n.type);
    final kind = _architectureTypes.contains(from.type)
        ? EdgeEditKind.architecture
        : isGsn(from) && isGsn(to)
            ? EdgeEditKind.gsn
            : EdgeEditKind.other;
    String nameOf(GsnNode n) => _architectureTypes.contains(n.type) &&
            n.module.isNotEmpty
        ? n.module
        : GsnNode._displayName(n.type);
    final result = await showDialog<EdgeEditResult>(
      context: context,
      builder: (_) => EdgeEditDialog(
        title: '${nameOf(from)} → ${nameOf(to)} の線',
        kind: kind,
        initialMultiplicity: edge.multiplicity,
        initialCardinality: edge.cardinality,
        initialAcp: edge.acp,
        initialArchHead: edge.archHead,
        initialArchTail: edge.archTail,
        initialFromInterface: edge.fromInterface,
        initialToInterface: edge.toInterface,
        recordMode: recordEditModeFor(from, to, edge),
        initialRecordLink: edge.recordLink,
        initialRecordKey: edge.recordKey,
        fromName: nameOf(from),
        toName: nameOf(to),
      ),
    );
    if (result == null || !mounted) return;
    // 線を引いた直後のキー入力は、線を引いた操作と一緒に戻せるよう履歴を分けない
    if (!justCreated) _saveToHistory();
    setState(() {
      if (result.delete) {
        _edges.remove(edge);
      } else {
        edge
          ..multiplicity = result.multiplicity
          ..cardinality = result.cardinality
          ..acp = result.acp
          ..archHead = result.archHead
          ..archTail = result.archTail
          ..fromInterface = result.fromInterface
          ..toInterface = result.toInterface
          ..recordLink = result.recordLink
          ..recordKey = result.recordKey;
      }
    });
    _saveToLocalStorage();
  }

  void _importJson() {
    // 1. HTMLのファイル入力要素を作成
    final input = html.FileUploadInputElement()..accept = '.json';
    input.click(); // ファイル選択ダイアログを開く

    input.onChange.listen((e) {
      final files = input.files;
      if (files!.isEmpty) return;

      final file = files[0];
      final reader = html.FileReader();

      // 2. ファイルをテキストとして読み込む
      reader.onLoadEnd.listen((e) {
        try {
          final jsonString = reader.result as String;
          final data = jsonDecode(jsonString);

          // 3. データのパースと状態の更新
          _saveToHistory();
          final newNodes = (data['nodes'] as List)
              .map((nodeData) => GsnNode.fromJson(nodeData))
              .toList();

          final newEdges = (data['edges'] as List)
              .map((edgeData) => GsnEdge.fromJson(edgeData))
              .toList();
          _absorbUndevelopedNodes(newNodes, newEdges);
          absorbRecordNodes(newNodes, newEdges);

          setState(() {
            _nodes.clear();
            _edges.clear();
            _nodes.addAll(newNodes);
            _edges.addAll(newEdges);
            _diagramInfo = DiagramInfo.fromJson(data['diagram']);
            _openCloudName = null;

            // ノードカウンターの更新
            if (_nodes.isNotEmpty) {
              // max() を使うために 'dart:math' が必要
              _nodeCounter = _nodes.map((n) => n.id).reduce(max) + 1;
            } else {
              _nodeCounter = 1;
            }
          });

          _saveToLocalStorage();
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('ローカルファイルから図を読み込みました。')),
          );

        } catch (e) {
          _showResultDialog('読込エラー', 'ファイルの解析に失敗しました。\n$e');
        }
      });

      reader.readAsText(file, 'utf-8');
    });
  }

  /// 結果表示用の汎用ダイアログ
  void _showResultDialog(String title, String content) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Scrollbar(
          child: SingleChildScrollView(
            child: Text(content),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('閉じる'),
          ),
        ],
      ),
    );
  }


  @override
  Widget build(BuildContext context) {
    // ★追加(接続キャンセル): Escキーで接続待ちを解除する。
    // ラベル編集などのダイアログは別ルートなので、開いている間はそちらがキーを受け取る
    // （Escでダイアログが閉じる従来の挙動は変わらない）。
    return Focus(
      autofocus: true,
      onKeyEvent: (node, event) {
        if (event is! KeyDownEvent) return KeyEventResult.ignored;
        // ダイアログの入力中はフォーカスが別のルートにあるので、ここには来ない。
        final keyboard = HardwareKeyboard.instance;
        final shortcut = editorShortcutFor(
          event.logicalKey,
          meta: keyboard.isMetaPressed,
          control: keyboard.isControlPressed,
          shift: keyboard.isShiftPressed,
          alt: keyboard.isAltPressed,
        );
        if (shortcut == null) return KeyEventResult.ignored;
        return _runShortcut(shortcut)
            ? KeyEventResult.handled
            : KeyEventResult.ignored;
      },
      child: Scaffold(
      // 複数選択中の操作は、ツールバーのボタンの位置を動かさないよう画面の下に出す
      floatingActionButton: _selectionMode ? _buildSelectionBar() : null,
      floatingActionButtonLocation: FloatingActionButtonLocation.centerFloat,
      appBar: AppBar(
        title: const Text('GSNエディタ'),
        centerTitle: false,
        // 幅が足りないときにはみ出さないよう、ボタンの列を横スクロールできるようにする。
        actions: [
          Flexible(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _buildFileMenu(),
                  if (_cloudReady)
                    IconButton(
                      icon: const Icon(Icons.save),
                      onPressed: _openCloudName == null ? null : _overwriteCloud,
                      tooltip: _openCloudName == null
                          ? '上書き保存（アカウントから開いた図・保存した図に使えます）'
                          : '上書き保存（「$_openCloudName」） ${shortcutLabel(EditorShortcut.save)}',
                    ),
                  _toolbarDivider(),
                  IconButton(
                    icon: const Icon(Icons.undo),
                    onPressed: _undoStack.isEmpty ? null : _undo,
                    tooltip: '元に戻す  ${shortcutLabel(EditorShortcut.undo)}',
                  ),
                  IconButton(
                    icon: const Icon(Icons.redo),
                    onPressed: _redoStack.isEmpty ? null : _redo,
                    tooltip: 'やり直す  ${shortcutLabel(EditorShortcut.redo)}',
                  ),
                  IconButton(
                    icon: const Icon(Icons.account_tree),
                    tooltip: '自動レイアウト',
                    onPressed: _nodes.isEmpty ? null : _autoLayout,
                  ),
                  _toolbarDivider(),
                  IconButton(
                    icon: Icon(
                      Icons.select_all,
                      color: _selectionMode ? Colors.orange : null,
                    ),
                    onPressed: _toggleSelectionMode,
                    tooltip: '複数選択モード切替（${shortcutLabel(EditorShortcut.selectAll)} で全て選択、${shortcutLabel(EditorShortcut.selectAll).replaceAll('A', '')}クリックで追加、Esc で終了）',
                  ),
                  IconButton(
                    icon: Icon(
                        _deleteMode ? Icons.delete_forever : Icons.delete_outline),
                    onPressed: _toggleDeleteMode,
                    tooltip: '削除モード切替（Esc で終了。選択中のノードは ${shortcutLabel(EditorShortcut.delete)} キーでも消せます）',
                  ),
                  _toolbarDivider(),
                  _buildEvaluateButton(),
                  // エディタのアカウント（ログイン/ログアウト）
                  IconButton(
                    icon: Icon(
                      _user != null ? Icons.person : Icons.person_outline,
                      // 青: 使える状態 / オレンジ: メールアドレス未確認
                      color: _user == null
                          ? null
                          : (_cloudReady ? Colors.blue : Colors.orange),
                    ),
                    onPressed: _openAccount,
                    tooltip: _user == null
                        ? 'ログイン / 新規登録'
                        : _cloudReady
                            ? 'アカウント（${_user!.email ?? ""}）'
                            : 'アカウント（メールアドレス未確認）',
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
      body: Row(
        children: [
          const SingleChildScrollView(
            child: GsnPalette(),
          ),
          Expanded(
            child: DragTarget<GsnNodeType>(
              key: _dragTargetKey,
              builder: (context, candidateData, rejectedData) {
                return GestureDetector(
                onTapDown: (e) {
                  final sceneP = _tc.toScene(e.localPosition);
                  if (_selectionMode) {
                    // 選択解除はonTapで行う（onTapDownはドラッグ開始時にも発火するため）
                  } else if (_deleteMode) {
                  } else if (_hitTestAnyNode(sceneP)) {
                    // ★変更(エッジ接続): ノード上のタップはノード側のGestureDetectorに任せ、
                    // ここでは何もしない。以前はこの位置で無条件に _connecting = null して
                    // いたが、キャンバス側のonTapDownは押下が kPressTimeout(100ms) を超えると
                    // ジェスチャーアリーナの決着を待たずに発火する。そのため2ノード目を
                    // ゆっくり押すと、ノードのonTapが走る前に接続待ち状態が消え、エッジが
                    // 張られずにそのノードが新しい始点になってしまっていた
                    // （素早くクリックしたときだけ繋がる、という症状）。
                  } else if (_connecting != null) {
                    // 空白部分のタップは接続のキャンセル
                    _cancelConnecting();
                  } else {
                    // ★変更(誤削除の防止): ノード上のタップではエッジ削除の判定をしない。
                    // 詳細は _hitTestAnyNode() のコメントを参照。
                    for (var edge in List.from(_edges)) {
                      if (_hitTestEdge(sceneP, edge)) {
                        _editEdge(edge);
                        break;
                      }
                    }
                  }
                },
                onTap: () {
                  // 選択モード中に空白部分をタップしたら選択解除
                  // (ノード上のタップはノード側のGestureDetectorが勝つためここには来ない)
                  if (_selectionMode) {
                    if (_selectionByModifier) {
                      _leaveModifierSelection();
                    } else {
                      _clearSelection();
                    }
                  }
                },
                // ★追加(接続キャンセル): 右クリックで接続待ちを解除する。
                // ノード側のGestureDetectorには副ボタンのハンドラを置いていないので、
                // ノードの上で右クリックしてもこちらが拾う（どちらでもキャンセルしたいため）。
                onSecondaryTap: _cancelConnecting,
                onPanStart: !_selectionMode ? null : (d) {
                  setState(() {
                    _selectionRectStart = _tc.toScene(d.localPosition);
                    _selectionRectEnd = _tc.toScene(d.localPosition);
                  });
                },
                onPanUpdate: !_selectionMode ? null : (d) {
                  setState(() {
                    _selectionRectEnd = _tc.toScene(d.localPosition);
                  });
                },
                onPanEnd: !_selectionMode ? null : (d) {
                  if (_selectionRectStart != null && _selectionRectEnd != null) {
                    final rect = Rect.fromPoints(_selectionRectStart!, _selectionRectEnd!);
                    setState(() {
                      for (final n in _nodes) {
                        final nodeRect = Rect.fromLTWH(
                            n.position.dx, n.position.dy, n.width, n.height);
                        if (rect.overlaps(nodeRect)) {
                          _selectedNodeIds.add(n.id);
                        }
                      }
                      _selectionRectStart = null;
                      _selectionRectEnd = null;
                    });
                  }
                },
                child: InteractiveViewer(
                  transformationController: _tc,
                  minScale: 0.25,
                  maxScale: 4,
                  panEnabled: !_selectionMode,
                  scaleEnabled: true,
                  constrained: false,
                  boundaryMargin: const EdgeInsets.all(2000),
                  child: Builder(builder: (context) {
                    // ★追加(折りたたみ): 畳まれたノードの子孫を非表示にする
                    final hiddenIds = _computeHiddenNodeIds();
                    final visibleNodes =
                        _nodes.where((n) => !hiddenIds.contains(n.id)).toList();
                    final visibleEdges = _edges
                        .where((e) =>
                            !hiddenIds.contains(e.fromId) &&
                            !hiddenIds.contains(e.toId))
                        .toList();
                    return MouseRegion(
                      // ★追加(接続プレビュー): 接続待ちのあいだ、カーソルを追う線を描くために
                      // ホバー座標を拾う。InteractiveViewerの内側に置いているので
                      // localPosition はすでにシーン座標（図そのものの座標系）になっている。
                      onHover: (e) {
                        if (_connecting == null) return;
                        _connectPreviewEnd.value = e.localPosition;
                      },
                      child: SizedBox(
                    width: _worldSize.width,
                    height: _worldSize.height,
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        if (_gridSnapEnabled)
                          Positioned.fill(
                            child: CustomPaint(
                              painter: GridPainter(gridSize: _gridSize),
                            ),
                          ),
                        Positioned.fill(
                          child: CustomPaint(
                            painter: GsnEdgePainter(_nodes, visibleEdges,
                                connectingId: _connecting),
                          ),
                        ),
                        // ★追加(接続プレビュー): 始点ノードからカーソルへ破線を描く層。
                        // 「次にクリックしたノードが終点になる」ことを見て分かるようにする。
                        // IgnorePointerで当たり判定には一切影響させない。
                        Positioned.fill(
                          child: IgnorePointer(
                            child: CustomPaint(
                              painter: ConnectingPreviewPainter(
                                nodes: visibleNodes,
                                fromId: _connecting,
                                cursor: _connectPreviewEnd,
                              ),
                            ),
                          ),
                        ),
                        if (_selectionMode &&
                            _selectionRectStart != null &&
                            _selectionRectEnd != null)
                          Positioned(
                            left: min(_selectionRectStart!.dx, _selectionRectEnd!.dx),
                            top: min(_selectionRectStart!.dy, _selectionRectEnd!.dy),
                            child: IgnorePointer(
                              child: Container(
                                width: (_selectionRectStart!.dx - _selectionRectEnd!.dx).abs(),
                                height: (_selectionRectStart!.dy - _selectionRectEnd!.dy).abs(),
                                decoration: BoxDecoration(
                                  border: Border.all(
                                      color: Colors.blue.withOpacity(0.8),
                                      width: 1.5),
                                  color: Colors.blue.withOpacity(0.1),
                                ),
                              ),
                            ),
                          ),
                        ...visibleNodes.map((node) {
                          final isConnecting = _connecting == node.id;
                          return Positioned(
                            left: node.position.dx,
                            top: node.position.dy,
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              // ★変更(折りたたみ): 折りたたみバッジは独立したGestureDetectorとしては
                              // 実装しない（このノード本体のGestureDetectorに onPanStart/onPanUpdate が
                              // 同居しており、入れ子のGestureDetectorではジェスチャーアリーナで
                              // タップがpan側に取られてバッジのタップが拾えなかったため）。
                              // onTapのシグネチャ自体は変えず、onTapDownで座標だけ先に拾っておく。
                              onTapDown: (details) =>
                                  _lastTapDownLocalPos = details.localPosition,
                              onTap: () {
                                final pos = _lastTapDownLocalPos;
                                final hasChildren = _canCollapse(node);
                                if (pos != null &&
                                    hasChildren &&
                                    pos.dx >= 0 &&
                                    pos.dx <= _collapseBadgeHitArea &&
                                    pos.dy >= 0 &&
                                    pos.dy <= _collapseBadgeHitArea) {
                                  _toggleCollapse(node.id);
                                  return;
                                }
                                // ⌘クリック（Ctrl クリック）は Finder と同じく選択の足し引き
                                if (!_deleteMode && _multiSelectKeyPressed) {
                                  _toggleNodeInSelection(node);
                                } else if (_selectionMode &&
                                    _selectionByModifier) {
                                  // 修飾キーなしのクリックは、そのノードだけを選んだ普段の状態に戻る
                                  _leaveModifierSelection();
                                  _handleTapNode(node);
                                } else if (_selectionMode) {
                                  setState(() {
                                    if (_selectedNodeIds.contains(node.id)) {
                                      _selectedNodeIds.remove(node.id);
                                    } else {
                                      _selectedNodeIds.add(node.id);
                                    }
                                  });
                                } else {
                                  _handleTapNode(node);
                                }
                              },
                              onPanStart: (_) => _saveToHistory(),
                              onPanUpdate: (d) {
                                final scale = _tc.value.getMaxScaleOnAxis();
                                setState(() {
                                  if (_selectionMode &&
                                      _selectedNodeIds.contains(node.id)) {
                                    // 選択中の全ノードを一括移動
                                    for (final n in _nodes) {
                                      if (_selectedNodeIds.contains(n.id)) {
                                        n.position = _snapToGrid(
                                            n.position + d.delta / scale);
                                      }
                                    }
                                  } else {
                                    node.position = _snapToGrid(
                                        node.position + d.delta / scale);
                                  }
                                });
                              },
                              onPanEnd: (d) => _saveToLocalStorage(),
                              onDoubleTap: () =>
                                  !_deleteMode ? _editLabel(node) : null,
                              child: Stack(
                                clipBehavior: Clip.none,
                                children: [
                                  if (isConnecting)
                                    Container(
                                      width: node.width,
                                      height: node.height,
                                      decoration: BoxDecoration(boxShadow: [
                                        BoxShadow(
                                          color: Colors.blue.withOpacity(0.8),
                                          blurRadius: 10,
                                          spreadRadius: 4,
                                        )
                                      ]),
                                    ),
                                  // 選択ハイライト
                                  if (_selectionMode &&
                                      _selectedNodeIds.contains(node.id))
                                    Positioned(
                                      left: -3,
                                      top: -3,
                                      child: IgnorePointer(
                                        child: Container(
                                          width: node.width + 6,
                                          height: node.height + 6,
                                          decoration: BoxDecoration(
                                            border: Border.all(
                                                color: Colors.orange,
                                                width: 3),
                                            borderRadius:
                                                BorderRadius.circular(4),
                                          ),
                                        ),
                                      ),
                                    ),
                                  _buildGsnShapeWidget(
                                    node,
                                    // ★追加(Dialectic): DefeaterがdefeatedかinDoubtかを表示に反映する
                                    defeaterBacked:
                                        node.type == GsnNodeType.defeater
                                            ? _isDefeaterBacked(
                                                node, _nodes, _edges)
                                            : false,
                                  ),
                                  // ★追加(折りたたみ): 子を持つノードにだけ、折りたたみ用のバッジを表示する。
                                  // このバッジ自体はIgnorePointerにして独自のヒットテストを持たせない
                                  // （タップ判定はノード本体のGestureDetector側のonTapで座標判定している。
                                  // 理由は上のonTapDown/onTap側のコメントを参照）。
                                  // 位置とサイズは_collapseBadge*定数で判定領域と揃える。
                                  if (_canCollapse(node))
                                    Positioned(
                                      left: _collapseBadgeInset,
                                      top: _collapseBadgeInset,
                                      child: IgnorePointer(
                                        child: Container(
                                          width: _collapseBadgeSize,
                                          height: _collapseBadgeSize,
                                          decoration: BoxDecoration(
                                            shape: BoxShape.circle,
                                            color: Colors.white,
                                            border: Border.all(
                                                color: Colors.black54),
                                          ),
                                          alignment: Alignment.center,
                                          child:
                                              _collapsedNodeIds.contains(node.id)
                                                  ? Text(
                                                      '+${_countDescendants(node.id)}',
                                                      style: const TextStyle(
                                                          fontSize: 9,
                                                          fontWeight:
                                                              FontWeight.bold,
                                                          color:
                                                              Colors.black87),
                                                    )
                                                  : const Icon(Icons.remove,
                                                      size: 12,
                                                      color: Colors.black87),
                                        ),
                                      ),
                                    ),
                                  if (_deleteMode)
                                    Positioned(
                                      right: -8,
                                      top: -8,
                                      child: IconButton(
                                        icon: const Icon(Icons.close,
                                            size: 16, color: Colors.red),
                                        onPressed: () =>
                                            _confirmDeleteNode(node),
                                      ),
                                    ),
                                  Positioned(
                                    right: -8,
                                    bottom: -8,
                                    child: _ResizeHandle(
                                      onDragStart: () => _saveToHistory(),
                                      onDrag: (dx, dy) {
                                        final scale =
                                            _tc.value.getMaxScaleOnAxis();
                                        setState(() {
                                          node.width = (node.width + dx / scale)
                                              .clamp(_minW, _maxW);
                                          node.height =
                                              (node.height + dy / scale)
                                                  .clamp(_minH, _maxH);
                                        });
                                      },
                                      onDragEnd: () => _saveToLocalStorage(),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        }),
                        // ★追加(GSN v3 パターン拡張): "{変数}" を含む要素に未具体化の印を重ねる
                        Positioned.fill(
                          child: IgnorePointer(
                            child: CustomPaint(
                              painter: _NodeMarkerPainter(visibleNodes,
                                  unknownNames: unknownPlaceholders(
                                      visibleNodes, visibleEdges)),
                            ),
                          ),
                        ),
                      ],
                    ),
                    ),
                    );
                  }),
                ),
              );
            },
            onAcceptWithDetails: (details) {
              // details.offset はグローバル座標のため、
              // DragTarget のローカル座標に変換してから toScene() に渡す
              final renderBox = _dragTargetKey.currentContext!
                  .findRenderObject()! as RenderBox;
              final localOffset = renderBox.globalToLocal(details.offset);
              final scenePosition = _tc.toScene(localOffset);
              if (details.data == GsnNodeType.fileList) {
                _addFileListNode(scenePosition);
              } else {
                _addNode(details.data, scenePosition);
              }
            },
          ),
        ),
        ],
      ),
      ),
    );
  }

  // ★追加(誤削除の防止): 指定座標がいずれかの「表示中の」ノードの矩形内にあるかを判定する。
  // キャンバス側のonTapDownはジェスチャーアリーナの決着前に発火するため、ノード上をタップしても
  // 必ず一度は発火してしまう（onTapと違い「子が勝つから来ない」が成立しない）。
  // そのためエッジ削除の判定前にこれで弾き、ノード上のタップ（折りたたみバッジ含む）が
  // 誤ってエッジ削除を引き起こさないようにする。
  bool _hitTestAnyNode(Offset p) {
    final hiddenIds = _computeHiddenNodeIds();
    for (final n in _nodes) {
      if (hiddenIds.contains(n.id)) continue;
      final rect =
          Rect.fromLTWH(n.position.dx, n.position.dy, n.width, n.height);
      // 折りたたみバッジやリサイズハンドルはノード矩形の外側にもわずかにはみ出すため、
      // 少し広げた範囲を「ノード上」とみなす。
      if (rect.inflate(10).contains(p)) return true;
    }
    return false;
  }

  // エッジをクリックしたかを判定する。エッジはfrom下辺中央→to上辺中央の直線として近似し、10px以内をヒットとする。
  bool _hitTestEdge(Offset p, GsnEdge edge) {
    try {
      final fromNode = _nodes.firstWhere((n) => n.id == edge.fromId);
      final toNode = _nodes.firstWhere((n) => n.id == edge.toId);
      final special = _specialEdgeSegment(fromNode, toNode);
      if (special != null) {
        return _pointLineDistance(p, special.$1, special.$2) < 10;
      }
      final diamondTop = _sideAttachedTypes.contains(toNode.type)
          ? null
          : _choiceDiamondTop(fromNode);
      final a = diamondTop?.translate(0, _choiceDiamondSize.height) ??
          fromNode.position + Offset(fromNode.width / 2, fromNode.height);
      final b = toNode.position + Offset(toNode.width / 2, 0);
      return _pointLineDistance(p, a, b) < 10;
    } catch (e) {
      return false;
    }
  }

  double _pointLineDistance(Offset p, Offset a, Offset b) {
    final l2 = (b - a).distanceSquared;
    if (l2 == 0) return (p - a).distance;
    var t = ((p - a).dx * (b - a).dx + (p - a).dy * (b - a).dy) / l2;
    t = t.clamp(0, 1);
    final proj = a + (b - a) * t;
    return (p - proj).distance;
  }


  // 普通の要素と Away 要素は同じダイアログで編集し、「別の図を参照する」で種類を切り替える。
  // 保存形式と評価では、これまでどおり AwayGoal などの別の種類として扱う。
  Future<void> _editLabel(GsnNode node) async {
    final baseType = _awayTargetTypes[node.type] ?? node.type;
    final awayType = _awayTypeOf[baseType];
    final canBeUndeveloped =
        baseType == GsnNodeType.goal || baseType == GsnNodeType.strategy;
    final hasSupportChild = hasSupportingChild(node, _nodes, _edges);
    final contract = _diagramInfo.isContract;
    final isWholeRef = _wholeModuleReferenceTypes.contains(node.type) ||
        _architectureTypes.contains(node.type);

    final result = await showDialog<NodeEditResult>(
      context: context,
      builder: (_) => NodeEditDialog(
        typeName: GsnNode._displayName(baseType),
        initialLabel: node.label,
        initialModule: node.module,
        initialIsAway: _refersToModuleType(node.type),
        initialIsPublic: node.public,
        initialIsUndeveloped: node.undeveloped,
        initialChoice: node.choice,
        initialChoiceMultiplicity: node.choiceMultiplicity,
        initialChoiceCardinality: node.choiceCardinality,
        initialAcp: node.acp,
        initialContractPending: node.contractPending,
        isModuleReference: isWholeRef,
        moduleFieldLabel: switch (node.type) {
          GsnNodeType.archModule => 'モジュール名',
          GsnNodeType.archContract => '契約モジュール名',
          GsnNodeType.contractReference => '参照先の契約モジュール名',
          _ => '参照先のモジュール名',
        },
        canReference: awayType != null,
        // 契約モジュールは公開する要素を持たない（1:4.7.3）
        canBePublic: awayType != null && !contract,
        canBeUndeveloped: canBeUndeveloped,
        canChoose: canBeUndeveloped,
        // ACP は成果物を参照する要素（Evidence / Context とその Away 版）に付ける（1:5.2.2）
        canHaveAcp: baseType == GsnNodeType.evidence ||
            baseType == GsnNodeType.context,
        canBeContractPending: baseType == GsnNodeType.goal && !contract,
        referenceBlockedReason: hasSupportChild && !contract
            ? 'この Goal の下に子があるので Away にできません。論証は参照先の図に書きます。'
            : null,
        undevelopedHint: canBeUndeveloped
            ? '子のない ${GsnNode._displayName(baseType)} は、印を付けなくても評価結果で未展開になります。'
            : null,
        // 変数が複数のときは Record（CSV の 1 行など）を受け取り、同じ名前の列の値が入る（build_gsn.py）
        labelHint: switch (node.type) {
          GsnNodeType.lambda => '変数名。複数あるときは「system, sil」のようにカンマで区切ると、'
              'CSV の行の同じ名前の列の値がそれぞれに入ります。',
          GsnNodeType.valueList => '値を 1 行に 1 つずつ書きます（カンマや読点で区切っても構いません）。'
              'Map につなぐと、値ごとに論証ができます。',
          _ => null,
        },
        multilineLabel: node.type == GsnNodeType.valueList,
        pickModule: _pickModule,
        pickClaim: (module) => _pickPublicClaim(module, baseType),
      ),
    );
    if (result == null || !mounted) return;

    _saveToHistory();
    setState(() {
      node.applyEdit(result);
      // 値リストは値を縦に並べるので、値の数に合わせて高さを伸ばす（縮めはしない）
      if (node.type == GsnNodeType.valueList) {
        final lines = valueListItems(node.label).length;
        node.height = max(node.height, 18.0 * lines + 24);
      }
    });
    _saveToLocalStorage();
  }

  /// Away 要素の参照先にする図を、アカウントに保存した図の一覧から選ぶ
  Future<String?> _pickModule() async {
    if (_cloudBlockedReason != null) {
      _showResultDialog('保存した図を選べません', _cloudBlockedReason!);
      return null;
    }
    if (!await _ensureUnlocked() || !mounted) return null;
    try {
      final names = [
        for (final d in await _cloudService.list())
          if (!d.unreadable) d.name
      ];
      return await _pickFromList('参照先の図を選ぶ', names, 'アカウントに保存した図がありません。');
    } catch (e) {
      _showResultDialog('図の一覧を読めません', '$e');
      return null;
    }
  }

  /// Away 要素の説明文を、参照先の図の公開された要素（[targetType] の種類）から選ぶ
  Future<String?> _pickPublicClaim(String module, GsnNodeType targetType) async {
    final targetName = GsnNode._displayName(targetType);
    if (module.isEmpty) {
      _showResultDialog('参照先の図が未設定です', '先に参照先のモジュール名を入れてください。');
      return null;
    }
    if (_cloudBlockedReason != null) {
      _showResultDialog('公開 $targetName を選べません', _cloudBlockedReason!);
      return null;
    }
    if (!await _ensureUnlocked() || !mounted) return null;
    try {
      final claims = await ModuleResolver.cloud(_cloudService)
          .publicClaims(module, targetType: targetType);
      if (claims == null) {
        _showResultDialog('参照先の図がありません', '「$module」という名前の図はアカウントにありません。');
        return null;
      }
      return await _pickFromList('「$module」の公開 $targetName', claims,
          '公開 $targetName がありません。参照先の図で $targetName を編集し「公開する」にチェックしてください。');
    } catch (e) {
      _showResultDialog('参照先の図を読めません', '$e');
      return null;
    }
  }

  Future<String?> _pickFromList(String title, List<String> items, String emptyText) {
    return showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(title),
        children: items.isEmpty
            ? [Padding(padding: const EdgeInsets.all(16), child: Text(emptyText))]
            : [
                for (final item in items)
                  SimpleDialogOption(
                    onPressed: () => Navigator.pop(ctx, item),
                    child: Text(item),
                  ),
              ],
      ),
    );
  }

  /// CSVを選んでアカウント（Firestore）に保存する。同じ名前のCSVがあれば上書きを確認する。
  Future<void> _uploadCsv() async {
    if (_cloudBlockedReason != null) {
      _showResultDialog('CSVをアップロードできません', _cloudBlockedReason!);
      return;
    }

    final input = html.FileUploadInputElement()..accept = '.csv';
    input.click();

    input.onChange.listen((e) async {
      final files = input.files;
      if (files == null || files.isEmpty) return;

      final file = files[0];
      final reader = html.FileReader();

      reader.onLoadEnd.listen((e) async {
        // 評価用Pythonは UTF-8 として読むため、それ以外（Excel の Shift_JIS 保存など）はここで弾く
        final String content;
        try {
          content = utf8
              .decode(reader.result as List<int>)
              .replaceFirst('\uFEFF', ''); // BOM付きUTF-8も受け付ける
        } on FormatException {
          _showResultDialog('アップロード失敗',
              'CSVの文字コードが UTF-8 ではありません。\n'
              'Excel の場合は「CSV UTF-8（コンマ区切り）」で保存し直してください。');
          return;
        }

        if (!await _ensureUnlocked()) return;
        try {
          if (await _csvService.exists(file.name)) {
            if (!mounted) return;
            final overwrite = await showDialog<bool>(
              context: context,
              builder: (ctx) => AlertDialog(
                title: const Text('上書きの確認'),
                content: Text('「${file.name}」はすでにアカウントにあります。上書きしますか？'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: const Text('キャンセル')),
                  TextButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: const Text('上書き')),
                ],
              ),
            );
            if (overwrite != true) return;
          }

          await _csvService.save(file.name, content);
          final preview = const LineSplitter().convert(content).take(5).join('\n');
          _showResultDialog('アップロード完了: ${file.name}', '先頭5行:\n$preview');
        } catch (err) {
          _showResultDialog('アップロード失敗', '$err');
        }
      });

      reader.readAsArrayBuffer(file);
    });
  }

  /// アカウントのCSVの一覧（中身の確認・削除）
  Future<void> _openCsvManager() async {
    if (!await _ensureUnlocked() || !mounted) return;
    final usedNames = _nodes
        .where((n) => n.type == GsnNodeType.fileList)
        .map((n) => n.label.trim())
        .toSet();
    await showDialog<void>(
      context: context,
      builder: (ctx) => CsvManagerDialog(service: _csvService, usedNames: usedNames),
    );
  }

  /// アカウントのCSVから1つ選んで FileList ノードを置く
  Future<void> _addFileListNode(Offset position) async {
    if (_cloudBlockedReason != null) {
      _showResultDialog('CSVファイルを使えません', _cloudBlockedReason!);
      return;
    }
    if (!await _ensureUnlocked()) return;
    try {
      final files = await _csvService.listNames();

      if (!mounted) return;

      if (files.isEmpty) {
        _showResultDialog('CSVファイルなし', 'まずCSVをアカウントにアップロードしてください。');
        return;
      }

      String? selected = files.first;

      await showDialog(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            title: const Text('CSVファイルを選択'),
            content: DropdownButton<String>(
              value: selected,
              isExpanded: true,
              items: files
                  .map((f) => DropdownMenuItem(value: f, child: Text(f)))
                  .toList(),
              onChanged: (v) => setDialogState(() => selected = v),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('キャンセル'),
              ),
              TextButton(
                onPressed: () {
                  Navigator.pop(ctx);
                  setState(() {
                    _nodes.add(GsnNode(
                      id: _nodeCounter++,
                      type: GsnNodeType.fileList,
                      position: position,
                      label: selected!,
                    ));
                  });
                  _saveToLocalStorage();
                },
                child: const Text('追加'),
              ),
            ],
          ),
        ),
      );
    } catch (e) {
      _showResultDialog('エラー', 'CSVファイルの一覧を取得できませんでした。\n$e');
    }
  }

  // 契約モジュールでは使えない要素・印の数（1:4.2、1:4.7.3）
  int _contractViolations() => _nodes
      .where((n) =>
          _wholeModuleReferenceTypes.contains(n.type) ||
          n.public ||
          n.contractPending)
      .length;

  Future<void> _editDiagramSettings() async {
    final result = await showDialog<DiagramInfo>(
      context: context,
      builder: (_) => DiagramSettingsDialog(
        initial: _diagramInfo.copy(),
        contractViolations: _contractViolations(),
      ),
    );
    if (result == null || !mounted) return;
    setState(() => _diagramInfo = result);
    _saveToLocalStorage();
  }

  Future<void> _showModuleInterface() async {
    final sections = buildModuleInterface(_nodes, _edges,
        moduleName: _openCloudName ?? '', info: _diagramInfo);
    final text = moduleInterfaceText(sections);
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('モジュールインタフェース'),
        content: SizedBox(
          width: 520,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final s in sections) ...[
                Text(s.title, style: const TextStyle(fontWeight: FontWeight.bold)),
                const SizedBox(height: 4),
                for (final item in s.items)
                  Padding(
                    padding: const EdgeInsets.only(left: 8, bottom: 2),
                    child: SelectableText('・$item'),
                  ),
                const SizedBox(height: 10),
              ],
              Text('GSN v3 1:4.6 の既定のインタフェースを、今の図から組み立てています。',
                  style: Theme.of(ctx).textTheme.bodySmall),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: text));
              if (ctx.mounted) {
                ScaffoldMessenger.of(ctx).showSnackBar(
                    const SnackBar(content: Text('インタフェースをコピーしました。')));
              }
            },
            child: const Text('テキストでコピー'),
          ),
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('閉じる')),
        ],
      ),
    );
  }

  void _exportJson() {
    final str = const JsonEncoder.withIndent('  ').convert(_diagramData());
    final bytes = utf8.encode(str);
    final blob = html.Blob([bytes]);
    final url = html.Url.createObjectUrlFromBlob(blob);
    html.AnchorElement(href: url)
      ..setAttribute('download', 'gsn.json')
      ..click();
    html.Url.revokeObjectUrl(url);
  }

  // 編集中の図（評価前）をPDFに書き出す。
  // 折りたたみ中のノードは画面に出ていないため、出力からも除く（見えている図＝出力）。
  Future<void> _exportPdf() async {
    final hiddenIds = _computeHiddenNodeIds();
    final visibleNodes =
        _nodes.where((n) => !hiddenIds.contains(n.id)).toList();
    final visibleEdges = _edges
        .where((e) =>
            !hiddenIds.contains(e.fromId) && !hiddenIds.contains(e.toId))
        .toList();

    try {
      await _exportDiagramPdf(
        nodes: visibleNodes,
        edges: visibleEdges,
        edgePainter: GsnEdgePainter(visibleNodes, visibleEdges),
        fileName: 'gsn.pdf',
      );
    } catch (e) {
      if (mounted) _showPdfErrorDialog(context, e);
    }
  }

  /// アカウントボタン: 未ログインならログインダイアログ、ログイン中ならアカウント情報
  /// （メールアドレス未確認なら確認メールの再送・確認状態の更新）とログアウト
  Future<void> _openAccount() async {
    if (_user == null) {
      final signedIn = await showDialog<bool>(
        context: context,
        builder: (ctx) => const AccountDialog(),
      );
      if (signedIn != true || !mounted) return;
      final user = FirebaseAuth.instance.currentUser;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${user?.email ?? ""} でログインしました。')),
      );
      // 未確認ならそのまま確認の案内を出す（新規登録直後は確認メール送信済み）
      if (user != null && !user.emailVerified) await _showAccountInfo();
      return;
    }
    await _showAccountInfo();
  }

  Future<void> _showAccountInfo() async {
    final signOut = await showDialog<bool>(
      context: context,
      builder: (ctx) => AccountInfoDialog(onOpenCryptoSettings: _openCryptoSettings),
    );
    if (signOut == true) {
      await _crypto.lock();
      await FirebaseAuth.instance.signOut();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('ログアウトしました。')),
        );
      }
    } else if (_cloudReady && mounted) {
      setState(() {}); // 確認済みになったらボタンを出す
    }
  }

  // ---- 評価実験のアンケート ----

  Future<void> _checkSurveyAdmin(User? user) async {
    final admin = user != null &&
        user.emailVerified &&
        await _surveyService.isAdmin(user.uid);
    if (mounted && user?.uid == _user?.uid && admin != _isSurveyAdmin) {
      setState(() => _isSurveyAdmin = admin);
    }
  }

  void _showMessage(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  /// アンケートに答える。ログインとメールアドレスの確認が要る。
  /// もう答えていれば前の回答を入れて開き、直して送り直せる。
  Future<void> _answerSurvey() async {
    final blocked = _cloudBlockedReason;
    if (blocked != null) {
      _showMessage('アンケートに答えるには、$blocked');
      if (_user == null) await _openAccount();
      return;
    }
    final uid = _user!.uid;
    Map<String, Object?>? previous;
    try {
      previous = await _surveyService.loadAnswers(uid);
    } catch (e) {
      _showMessage('アンケートを開けませんでした: $e');
      return;
    }
    if (!mounted) return;
    final response = await showDialog<SurveyResponse>(
      context: context,
      barrierDismissible: false,
      builder: (_) => SurveyDialog(initial: previous),
    );
    if (response == null) return;
    try {
      if (previous == null) {
        await _surveyService.submit(uid, response);
        _showMessage('アンケートを送信しました。ご協力ありがとうございました。');
      } else {
        await _surveyService.update(uid, response);
        _showMessage('アンケートの回答を更新しました。');
      }
    } catch (e) {
      _showMessage('送信できませんでした: $e');
    }
  }

  /// 研究者向け: 全員の回答を CSV で書き出す
  Future<void> _exportSurveyResponses() async {
    try {
      final responses = await _surveyService.listAll();
      if (responses.isEmpty) {
        _showMessage('まだ回答がありません。');
        return;
      }
      final blob = html.Blob([surveyResponsesToCsv(responses)], 'text/csv;charset=utf-8');
      final url = html.Url.createObjectUrlFromBlob(blob);
      html.AnchorElement(href: url)
        ..setAttribute('download', '$surveyId.csv')
        ..click();
      html.Url.revokeObjectUrl(url);
      _showMessage('${responses.length} 件の回答を書き出しました。');
    } catch (e) {
      _showMessage('回答を読み出せませんでした: $e');
    }
  }

  // ---- アカウント（Firestore）への保存・読み出し ----

  /// アカウントの図・CSVを使える状態にする（初回は暗号化の設定、2回目以降はパスフレーズでの解除）
  Future<bool> _ensureUnlocked() => ensureUnlocked(context, _crypto);

  /// 暗号化の設定（パスキーの登録・削除、パスフレーズの変更）。先に解除してから開く
  Future<void> _openCryptoSettings() async {
    if (!await _ensureUnlocked() || !mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => CryptoSettingsDialog(crypto: _crypto),
    );
  }

  /// 名前を聞いてアカウントに保存する。同名の図があれば上書きを確認する。
  Future<void> _saveToCloud() async {
    if (!await _ensureUnlocked() || !mounted) return;
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => CloudSaveDialog(initialName: _cloudDiagramName),
    );
    if (name == null || !mounted) return;

    try {
      if (await _cloudService.findIdByName(name) != null) {
        if (!mounted) return;
        final overwrite = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('上書きの確認'),
            content: Text('「$name」はすでに保存されています。上書きしますか？'),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('キャンセル')),
              TextButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text('上書き')),
            ],
          ),
        );
        if (overwrite != true) return;
      }

      await _writeToCloud(name);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('保存に失敗しました: $e')),
        );
      }
    }
  }

  /// 今編集している図（開いた・保存した図）に、名前を聞かずにそのまま上書きする。
  /// それまでの内容は版の履歴に残る。
  Future<void> _overwriteCloud() async {
    final name = _openCloudName;
    if (name == null || !await _ensureUnlocked() || !mounted) return;
    try {
      await _writeToCloud(name);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('保存に失敗しました: $e')),
        );
      }
    }
  }

  Future<void> _writeToCloud(String name) async {
    // 中身はローカルの「JSON保存」と同じ形式
    await _cloudService.save(name, jsonEncode(_diagramData()));
    _cloudDiagramName = name;
    if (mounted) {
      setState(() => _openCloudName = name);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('「$name」をアカウントに保存しました。')),
      );
    }
  }

  /// 自分の図の一覧から選んで開く（一覧から削除もできる）
  Future<void> _openFromCloud() async {
    if (!await _ensureUnlocked() || !mounted) return;
    final result = await showDialog<CloudOpenResult>(
      context: context,
      builder: (ctx) => CloudOpenDialog(service: _cloudService),
    );
    if (result == null) return;
    final selected = result.diagram;
    final version = result.version;

    try {
      final data = jsonDecode(version == null
          ? await _cloudService.load(selected.id)
          : await _cloudService.loadVersion(selected.id, version.id));
      _saveToHistory(); // 開く前の図に Undo で戻れるようにする
      setState(() {
        _nodes.clear();
        _edges.clear();
        _nodes.addAll((data['nodes'] as List).map((n) => GsnNode.fromJson(n)));
        _edges.addAll((data['edges'] as List).map((e) => GsnEdge.fromJson(e)));
        _absorbUndevelopedNodes(_nodes, _edges);
        absorbRecordNodes(_nodes, _edges);
        _nodeCounter = data['nodeCounter'] ?? 0;
        _diagramInfo = DiagramInfo.fromJson(data['diagram']);
      });
      _saveToLocalStorage();
      _cloudDiagramName = selected.name;
      setState(() => _openCloudName = selected.name);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text(version == null
                  ? '「${selected.name}」を開きました。'
                  : '「${selected.name}」の過去の版を開きました。保存すると最新の版になります。')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('読み込みに失敗しました: $e')),
        );
      }
    }
  }
}

// ノードタイプ別の形状ウィジェットを返す。
// Application/Mapはキャンバス上ではラベルを非表示にする（図形の形だけで型が識別できるため）。
// ★追加(Dialectic): defeaterBackedは呼び出し側(_edges等を参照できる箇所)で_isDefeaterBacked()を使って
// 計算し渡す。パレット表示などedges情報が無い場合は既定値false(inDoubtの見た目)のままにする。
Widget _buildGsnShapeWidget(GsnNode node,
    {bool isPalette = false, bool defeaterBacked = false}) {
  final labelStyle = TextStyle(
    fontSize: isPalette ? 10 : 12,
    fontWeight: FontWeight.bold,
    color: node.type == GsnNodeType.map ? Colors.white : Colors.black,
  );

  final label = Center(
    child: Padding(
      padding: const EdgeInsets.all(8.0),
      child: Text(
        node.label,
        textAlign: TextAlign.center,
        style: labelStyle,
        softWrap: true,
        overflow: TextOverflow.clip,
        maxLines: isPalette ? 2 : null,
      ),
    ),
  );

  Widget buildPainter(CustomPainter painter) {
    return CustomPaint(
      size: Size(node.width, node.height),
      painter: painter,
      child: SizedBox(width: node.width, height: node.height, child: label),
    );
  }

  switch (node.type) {
    case GsnNodeType.goal:
      return Container(
        width: node.width,
        height: node.height,
        decoration:
            BoxDecoration(color: Colors.lightBlue.shade100, border: Border.all()),
        child: label,
      );
    case GsnNodeType.strategy:
      return buildPainter(ParallelogramPainter(Colors.orangeAccent.shade100));
    case GsnNodeType.evidence:
      return buildPainter(EvidencePainter());
    case GsnNodeType.undeveloped:
      return buildPainter(UndevelopedPainter());
    case GsnNodeType.record:
      return buildPainter(RecordPainter());
    case GsnNodeType.lambda:
      // ラベルを楕円内部に描画するため CustomPaint に直接渡す
      return CustomPaint(
        size: Size(node.width, node.height),
        painter: LambdaPainter(label: node.label),
      );
    case GsnNodeType.application:
    // もしパレット上ならラベルを表示し、キャンバス上なら表示しない
      if (isPalette) {
        // ここを新しいクラス名に置き換える
        return buildPainter(ApplicationPainter()); // buildPainterはPainterとlabelを両方描画する
      } else {
        // CustomPaintを直接使ってPainterのみ描画する
        return CustomPaint(
          size: Size(node.width, node.height),
          // ここを新しいクラス名に置き換える
          painter: ApplicationPainter(),
        );
      }
    case GsnNodeType.map:
      if (isPalette) {
        return buildPainter(MapPainter());
      } else {
        return CustomPaint(
          size: Size(node.width, node.height),
          painter: MapPainter(),
        );
      }

    case GsnNodeType.stringLiteral:
      return buildPainter(StringLiteralPainter());
    case GsnNodeType.recordLabel:
      // CustomPaintを直接使い、painterにnode.labelを渡す
      return CustomPaint(
        size: Size(node.width, node.height),
        painter: RecordLabelPainter(label: node.label),
      );
    case GsnNodeType.recordAccess:

      // CustomPaintを直接使い、painterにnode.labelを渡す
      return CustomPaint(
        size: Size(node.width, node.height),
        painter: RecordAccessPainter(label: node.label),
      );

    case GsnNodeType.context:
      return buildPainter(RoundedRectPainter(Colors.purple.shade100, 12));

    case GsnNodeType.assumption:
      return buildPainter(AnnotatedOvalPainter(Colors.yellow.shade100, 'A'));

    case GsnNodeType.justification:
      return buildPainter(AnnotatedOvalPainter(Colors.teal.shade100, 'J'));

    case GsnNodeType.defeater: // ★変更(Dialectic): defeaterBackedでdefeated/inDoubtの見た目を切り替える
      return buildPainter(DefeaterPainter(backed: defeaterBacked));

    case GsnNodeType.awayGoal: // 説明文は帯の上の部分に描くので、Painterにラベルごと渡す
    case GsnNodeType.awaySolution:
    case GsnNodeType.awayContext:
    case GsnNodeType.awayAssumption:
    case GsnNodeType.awayJustification:
      final awayElement = CustomPaint(
        size: Size(node.width, node.height),
        painter: AwayElementPainter(
            type: node.type,
            label: node.label,
            module: node.module,
            status: node.awayStatus,
            isPalette: isPalette),
      );
      // 評価結果では帯の記号だけだと理由が分からないので、マウスを乗せると説明を出す
      final status = node.awayStatus;
      if (status == null) return awayElement;
      return Tooltip(
        message: '参照先「${node.module}」：${_awayStatusText(status)}',
        child: awayElement,
      );

    case GsnNodeType.instantiationData:
      return CustomPaint(
        size: Size(node.width, node.height),
        painter: InstantiationDataPainter(label: node.label, isPalette: isPalette),
      );

    case GsnNodeType.archModule:
    case GsnNodeType.archContract:
      return CustomPaint(
        size: Size(node.width, node.height),
        painter: ModuleReferencePainter(
            label: node.label,
            module: node.module,
            type: node.type,
            isPalette: isPalette),
      );

    case GsnNodeType.moduleReference:
    case GsnNodeType.contractReference:
      final moduleRef = CustomPaint(
        size: Size(node.width, node.height),
        painter: ModuleReferencePainter(
            label: node.label,
            module: node.module,
            status: node.awayStatus,
            type: node.type,
            isPalette: isPalette),
      );
      final refStatus = node.awayStatus;
      if (refStatus == null) return moduleRef;
      return Tooltip(
        message: '参照先「${node.module}」：${_awayStatusText(refStatus)}',
        child: moduleRef,
      );

    case GsnNodeType.x:
      return buildPainter(XPainter());

    case GsnNodeType.valueList:
      // 値を 1 行に 1 つずつ「・」付きで並べる。入りきらないときは文字を縮める
      return CustomPaint(
        size: Size(node.width, node.height),
        painter: ValueListPainter(),
        child: SizedBox(
          width: node.width,
          height: node.height,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 10, 12, 6),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(valueListDisplay(node.label), style: labelStyle),
            ),
          ),
        ),
      );

    case GsnNodeType.fileList:
      return Container(
        width: node.width,
        height: node.height,
        decoration: BoxDecoration(
          color: Colors.green.shade100,
          border: Border.all(color: Colors.green.shade700, width: 2),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(6.0),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.table_chart,
                    size: isPalette ? 12 : 16,
                    color: Colors.green.shade800),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    node.label,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: isPalette ? 10 : 12,
                      fontWeight: FontWeight.bold,
                      color: Colors.green.shade900,
                    ),
                    overflow: TextOverflow.ellipsis,
                    maxLines: isPalette ? 2 : 3,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
  }
}

/// 左のノードパレット。グループの見出しを押すと、そのグループを畳む／開く。
/// 畳んだグループはブラウザに覚えておき、次に開いたときも畳んだままにする。
class GsnPalette extends StatefulWidget {
  const GsnPalette({super.key});

  /// 畳んだグループの見出しを保存するキー。
  static const prefsKey = 'palette_collapsed';

  // パレットの表示順とグループ定義
  static const groups = [
    _PaletteGroup(
      label: 'GSN',
      types: [
        GsnNodeType.goal,
        GsnNodeType.strategy,
        GsnNodeType.context,
        GsnNodeType.evidence,
        GsnNodeType.assumption,
        GsnNodeType.justification,
        GsnNodeType.defeater, // ★追加(Defeater)
      ],
    ),
    _PaletteGroup(
      label: 'モジュール',
      types: [
        GsnNodeType.moduleReference,
        GsnNodeType.contractReference,
      ],
    ),
    _PaletteGroup(
      label: 'パターン',
      types: [
        GsnNodeType.instantiationData,
      ],
    ),
    _PaletteGroup(
      label: '構成図',
      types: [
        GsnNodeType.archModule,
        GsnNodeType.archContract,
      ],
    ),
    _PaletteGroup(
      label: 'λ 計算',
      types: [
        GsnNodeType.lambda,
        GsnNodeType.application,
        GsnNodeType.map,
        GsnNodeType.x,
      ],
    ),
    _PaletteGroup(
      label: 'レコード',
      types: [
        GsnNodeType.record,
        GsnNodeType.stringLiteral,
      ],
    ),
    _PaletteGroup(
      label: 'データ',
      types: [
        GsnNodeType.valueList,
        GsnNodeType.fileList,
      ],
    ),
  ];

  @override
  State<GsnPalette> createState() => _GsnPaletteState();
}

class _GsnPaletteState extends State<GsnPalette> {
  final Set<String> _collapsed = {};

  @override
  void initState() {
    super.initState();
    _loadCollapsed();
  }

  Future<void> _loadCollapsed() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getStringList(GsnPalette.prefsKey) ?? const [];
      if (!mounted || saved.isEmpty) return;
      setState(() => _collapsed.addAll(saved));
    } catch (_) {
      // 読めなくても全部開いた状態で使える
    }
  }

  Future<void> _toggle(String label) async {
    setState(() {
      if (!_collapsed.remove(label)) _collapsed.add(label);
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(GsnPalette.prefsKey, _collapsed.toList());
    } catch (_) {
      // 保存できなくても、この画面の間は畳んだまま
    }
  }

  @override
  Widget build(BuildContext context) {
    return Card(
      elevation: 4,
      margin: EdgeInsets.zero,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.zero),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8.0, vertical: 8.0),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            for (final group in GsnPalette.groups) ...[
              _PaletteHeader(
                label: group.label,
                collapsed: _collapsed.contains(group.label),
                onTap: () => _toggle(group.label),
              ),
              const Divider(height: 4, thickness: 1),
              // グループ内のノード（畳んでいるときは出さない）
              if (!_collapsed.contains(group.label))
                for (final type in group.types) _PaletteItem(type: type),
            ],
          ],
        ),
      ),
    );
  }
}

/// グループの見出し。押すと畳む／開く。
class _PaletteHeader extends StatelessWidget {
  final String label;
  final bool collapsed;
  final VoidCallback onTap;
  const _PaletteHeader(
      {required this.label, required this.collapsed, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: collapsed ? '$label を開く' : '$label を畳む',
      waitDuration: const Duration(milliseconds: 600),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(4),
        child: Padding(
          padding: const EdgeInsets.only(top: 8.0, bottom: 2.0),
          child: SizedBox(
            width: 80,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  collapsed ? Icons.chevron_right : Icons.expand_more,
                  size: 14,
                  color: Colors.black54,
                ),
                Flexible(
                  child: Text(
                    label,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.bold,
                      color: Colors.black54,
                      letterSpacing: 1.0,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// パレットのグループ定義クラス
class _PaletteGroup {
  final String label;
  final List<GsnNodeType> types;
  const _PaletteGroup({required this.label, required this.types});
}

class _PaletteItem extends StatelessWidget {
  final GsnNodeType type;
  const _PaletteItem({required this.type});

  @override
  Widget build(BuildContext context) {
    final nodeForShape = GsnNode(
      id: -1,
      type: type,
      position: Offset.zero,
      width: 80,
      height: 48,
      label: "",
    );
    final nodeForFeedback = GsnNode(
      id: -1,
      type: type,
      position: Offset.zero,
      width: 80,
      height: 48,
      label: GsnNode._displayName(type),
    );

    // 図形ウィジェットの生成
    final shapeWidget = _buildGsnShapeWidget(nodeForShape, isPalette: true);
    final feedbackWidget = _buildGsnShapeWidget(nodeForFeedback, isPalette: true);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8.0),
      child: Draggable<GsnNodeType>(
        data: type,
        // ドラッグ中の見た目（半透明の図形の中に文字）
        feedback: Material(
          elevation: 4.0,
          color: Colors.transparent,
          child: Opacity(
            opacity: 0.7,
            child: feedbackWidget,
          ),
        ),
        // ▼▼▼ パレット上の見た目（図形の下に文字を表示） ▼▼▼
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 図形部分（文字なし）
            shapeWidget,
            const SizedBox(height: 4), // 図形と文字の間隔
            // 文字部分
            SizedBox(
              width: 84,
              child: Text(
                GsnNode._displayName(type),
                style: const TextStyle(
                  fontSize: 11,
                  color: Colors.black87,
                  fontWeight: FontWeight.w500,
                ),
                textAlign: TextAlign.center,
                maxLines: 2,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ResizeHandle extends StatelessWidget {
  final VoidCallback? onDragStart;
  final void Function(double dx, double dy) onDrag;
  final VoidCallback onDragEnd;
  const _ResizeHandle({this.onDragStart, required this.onDrag, required this.onDragEnd});

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.resizeUpLeftDownRight,
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onPanStart: (_) => onDragStart?.call(),
        onPanUpdate: (d) => onDrag(d.delta.dx, d.delta.dy),
        onPanEnd: (d) => onDragEnd(),
        child: Container(
          width: 16,
          height: 16,
          decoration: BoxDecoration(
            color: Colors.white,
            border: Border.all(color: Colors.black54),
            borderRadius: BorderRadius.circular(3),
            boxShadow: const [BoxShadow(blurRadius: 1, spreadRadius: 0)],
          ),
          child: const Icon(Icons.drag_handle, size: 12, color: Colors.black54),
        ),
      ),
    );
  }
}

class GridPainter extends CustomPainter {
  final double gridSize;

  GridPainter({required this.gridSize});

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.grey.withOpacity(0.25)
      ..strokeWidth = 0.5;

    for (double x = 0; x < size.width; x += gridSize) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (double y = 0; y < size.height; y += gridSize) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
  }

  @override
  bool shouldRepaint(covariant GridPainter oldDelegate) =>
      oldDelegate.gridSize != gridSize;
}

// ★追加(接続プレビュー): 接続待ちのあいだ、始点ノードからカーソルまで破線を描く。
// 「いま接続待ちで、次にクリックしたノードが終点になる」ことを見て分かるようにするための
// 表示だけのもので、実際のエッジではないため保存も評価もされない。
// repaintにcursorを渡しているので、マウス移動では図全体をrebuildせずこの層だけ塗り直す。
class ConnectingPreviewPainter extends CustomPainter {
  final List<GsnNode> nodes;
  final int? fromId;
  final ValueNotifier<Offset?> cursor;

  ConnectingPreviewPainter({
    required this.nodes,
    required this.fromId,
    required this.cursor,
  }) : super(repaint: cursor);

  @override
  void paint(Canvas canvas, Size size) {
    final id = fromId;
    final end = cursor.value;
    if (id == null || end == null) return;

    GsnNode? from;
    for (final n in nodes) {
      if (n.id == id) {
        from = n;
        break;
      }
    }
    if (from == null) return;

    final rect = Rect.fromLTWH(
        from.position.dx, from.position.dy, from.width, from.height);
    // カーソルが始点ノードの中にあるあいだは線を出さない（潰れた線になるだけのため）。
    if (rect.contains(end)) return;

    final start = _edgePointToward(rect, end);
    final paint = Paint()
      ..color = Colors.blue.withOpacity(0.8)
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke;

    _drawDashedPath(
      canvas,
      Path()
        ..moveTo(start.dx, start.dy)
        ..lineTo(end.dx, end.dy),
      paint,
    );
    _drawArrowHead(canvas, start, end, paint);
  }

  // 矩形の中心からtowardへ伸ばした半直線が、矩形の枠と交わる点を返す。
  static Offset _edgePointToward(Rect rect, Offset toward) {
    final center = rect.center;
    final d = toward - center;
    if (d.dx == 0 && d.dy == 0) return center;
    // 各軸で枠に届くまでの倍率を出し、小さい方が実際にぶつかる辺になる。
    final tx = d.dx == 0 ? double.infinity : (rect.width / 2) / d.dx.abs();
    final ty = d.dy == 0 ? double.infinity : (rect.height / 2) / d.dy.abs();
    return center + d * min(tx, ty);
  }

  // 終点側に矢尻を描き、どちら向きに繋がるのか（始点→終点）を分かるようにする。
  static void _drawArrowHead(
      Canvas canvas, Offset start, Offset end, Paint paint) {
    const double len = 12;
    const double spread = 0.45; // 開き角(ラジアン)
    final angle = atan2(end.dy - start.dy, end.dx - start.dx);
    canvas.drawLine(
        end, end - Offset(cos(angle - spread), sin(angle - spread)) * len, paint);
    canvas.drawLine(
        end, end - Offset(cos(angle + spread), sin(angle + spread)) * len, paint);
  }

  @override
  bool shouldRepaint(covariant ConnectingPreviewPainter old) =>
      old.fromId != fromId || old.nodes != nodes || old.cursor != cursor;
}

// ★追加: 普通の親子の線とは違う描き方をする線の両端（描画とクリックの当たり判定で共用）。
// - Instantiation Data Reference（1:3.5）: 要素の上辺の角から三角の頂点へ点線
// - アーキテクチャ図（1:4.4）: モジュールの中心どうしを結ぶ線を、それぞれの箱の縁で切る
// それ以外の線は null。
(Offset, Offset)? _specialEdgeSegment(GsnNode from, GsnNode to) {
  Rect rectOf(GsnNode n) =>
      Rect.fromLTWH(n.position.dx, n.position.dy, n.width, n.height);
  if (from.type == GsnNodeType.instantiationData) {
    final idr = rectOf(from);
    final el = rectOf(to);
    final corner = idr.center.dx >= el.center.dx ? el.topRight : el.topLeft;
    return (idr.topCenter, corner);
  }
  if (_architectureTypes.contains(from.type) &&
      _architectureTypes.contains(to.type)) {
    final a = rectOf(from);
    final b = rectOf(to);
    return (
      ConnectingPreviewPainter._edgePointToward(a, b.center),
      ConnectingPreviewPainter._edgePointToward(b, a.center),
    );
  }
  return null;
}

class GsnEdgePainter extends CustomPainter {
  final List<GsnNode> nodes;
  final List<GsnEdge> edges;
  final int? connectingId;
  final bool isRemovalMode;

  GsnEdgePainter(
    this.nodes,
    this.edges, {
    this.connectingId,
    this.isRemovalMode = false,
  });

  // ノードの矩形上で、指定された点(point)に最も近い辺上の点を計算する
  Offset _getNearestPointOnRect(Rect rect, Offset point) {
    // ノードの中心
    final center = rect.center;
    // 中心から指定点へのベクトル
    final dir = point - center;

    // ノードの辺（上下左右）の座標
    final left = rect.left;
    final right = rect.right;
    final top = rect.top;
    final bottom = rect.bottom;

    // ベクトルがどの辺と交差するかを計算
    // (t = 0.5 のとき辺にぶつかる)
    final dx = dir.dx.abs() * rect.height;
    final dy = dir.dy.abs() * rect.width;

    if (dx > dy) {
      // 左右の辺に接続する場合
      final t = (rect.width / 2) / dir.dx.abs();
      // Y座標は中心から dir.dy の傾きで計算
      final yOffset = center.dy + dir.dy * t;

      return dir.dx > 0
          ? Offset(right, yOffset) // 右辺に接続
          : Offset(left, yOffset);  // 左辺に接続
    } else {
      // 上下の辺に接続する場合 (X座標をノードの中心に固定)
      return dir.dy > 0
          ? Offset(center.dx, bottom)
          : Offset(center.dx, top);
    }
  }

  // ----------------------------------------------------
  // 補助: Application/Map ノードの接続点を「役割」で決定する
  //   nodeIsFrom == true  → このノードが送り出し側（from）
  //   nodeIsFrom == false → このノードが受け取り側（to）
  // ----------------------------------------------------
  static const _callableTypes = {
    GsnNodeType.lambda,
    GsnNodeType.application,
    GsnNodeType.x,
    GsnNodeType.map,
  };

  // RecordLabel / RecordAccess は中央の縦線を接続点とするノード。
  // 常に topCenter（上端の線上）/ bottomCenter（下端の線上）で繋ぐ。
  static bool _usesLineCenterConnection(GsnNode node) =>
      node.type == GsnNodeType.recordLabel ||
      node.type == GsnNodeType.recordAccess;

  Offset _getAppOrMapPoint(
      GsnNode node, Rect rect, GsnNode otherNode, bool nodeIsFrom) {
    const double hubRatio = 0.4;
    const double hubCenterRatio = hubRatio * 0.5;

    // Application は縦線のX座標、Map はノード中央のX座標を使う
    final double lineX = node.type == GsnNodeType.application
        ? rect.left + node.width * hubCenterRatio
        : rect.center.dx;

    final topPoint    = Offset(lineX, rect.top);
    final bottomPoint = Offset(lineX, rect.bottom);
    final rightPoint  = Offset(rect.right, rect.center.dy);

    if (!nodeIsFrom) {
      // 受け取り側（親から繋がれる）→ 常に上
      return topPoint;
    }
    // 送り出し側: 相手が callable なら下、それ以外（引数）なら右
    return _callableTypes.contains(otherNode.type) ? bottomPoint : rightPoint;
  }

  // ----------------------------------------------------
  // 補助: 特殊ノード（Lambda/Application/Map）の接続候補点リストを取得する
  // ----------------------------------------------------
  List<Offset> _getSpecialPoints(GsnNode node, Rect rect) {
    if (node.type == GsnNodeType.lambda) {
      // Lambdaノードの接続点: 左側Tコネクタの上端・下端
      const double wRatioTee = 0.25;
      final double wTee = node.width * wRatioTee;
      final double tBarX = rect.left + wTee / 2;

      final specialTop = Offset(tBarX, rect.top);
      final specialBottom = Offset(tBarX, rect.bottom);
      return [specialTop, specialBottom];
    } else if (node.type == GsnNodeType.application) {
      // Applicationノードの接続点: 縦線の上端・下端・右端
      const double hubRatio = 0.4;
      const double hubCenterRatio = hubRatio * 0.5;
      final double lineX = rect.left + node.width * hubCenterRatio;

      final specialTop = Offset(lineX, rect.top);
      final specialBottom = Offset(lineX, rect.bottom);
      final specialRight = Offset(rect.right, rect.center.dy);
      return [specialTop, specialBottom, specialRight];
    } else if (node.type == GsnNodeType.map) {
      // Mapノードの接続点: 中央の黒い四角形の上端・下端・右端
      final rectSize = node.width * 0.4;
      final halfRectSize = rectSize / 2;

      final lineX = rect.center.dx;
      final rectTopY = rect.center.dy - halfRectSize;
      final rectBottomY = rect.center.dy + halfRectSize;

      final specialTop = Offset(lineX, rectTopY);
      final specialBottom = Offset(lineX, rectBottomY);
      final specialRight = Offset(rect.right, rect.center.dy);
      return [specialTop, specialBottom, specialRight];
    }
    return [];
  }

  // ----------------------------------------------------
  // 描画処理の本体: 全エッジを走査して線を引く
  // ----------------------------------------------------
  @override
  void paint(Canvas canvas, Size size) {
    // Choice の菱形を経由して描いた線の親（線を描き終えてから菱形を上に重ねる）
    final choiceParents = <GsnNode>{};
    for (final edge in edges) {
      final GsnNode fromNode;
      final GsnNode toNode;

      try {
        fromNode = nodes.firstWhere((n) => n.id == edge.fromId);
        toNode = nodes.firstWhere((n) => n.id == edge.toId);
      } catch (e) {
        continue;
      }

      final isSelected = (connectingId == fromNode.id || connectingId == toNode.id);
      final special = _specialEdgeSegment(fromNode, toNode);
      if (special != null) {
        final color = isRemovalMode
            ? Colors.red.withOpacity(0.5)
            : (isSelected ? Colors.blue.shade800 : Colors.black);
        if (fromNode.type == GsnNodeType.instantiationData) {
          final path = Path()
            ..moveTo(special.$1.dx, special.$1.dy)
            ..lineTo(special.$2.dx, special.$2.dy);
          _drawDashedPath(
              canvas,
              path,
              Paint()
                ..color = color
                ..strokeWidth = 1.2
                ..style = PaintingStyle.stroke,
              dashWidth: 2,
              dashGap: 3);
        } else {
          _paintModuleLink(canvas, special.$1, special.$2, edge, color,
              isSelected ? 2.5 : 1.5);
        }
        continue;
      }
      // ★追加(Dialectic): "challenges"関係（GSN v3のDialectic拡張）は他の関係と区別できるよう
      // 破線・赤系の色で描画する。選択中/削除モードの色は従来通り優先する。
      final isChallenge = _isChallengesEdge(toNode);
      // GSN v3: InContextOf（Context/Assumption/Justification へ）は白抜きの矢じり、
      // SupportedBy などそれ以外は黒塗りの矢じりで描き分ける
      final isInContextOf = _sideAttachedTypes.contains(toNode.type) ||
          _sideAttachedTypes.contains(fromNode.type);

      final paint = Paint()
        ..color = isRemovalMode
            ? Colors.red.withOpacity(0.5)
            : (isSelected
                ? Colors.blue.shade800
                : (isChallenge ? Colors.red.shade700 : Colors.black))
        ..strokeWidth = isSelected ? 3 : 2;

Offset startPoint = Offset.zero;
Offset endPoint   = Offset.zero;
// Map引数用L字接続の折れ点（null = 直線で描画）
Offset? _bend1;
Offset? _bend2;

      // 特殊ノード判定
      final bool fromIsLambda = fromNode.type == GsnNodeType.lambda;
      final bool toIsLambda = toNode.type == GsnNodeType.lambda;
      final bool fromIsApplication = fromNode.type == GsnNodeType.application;
      final bool toIsApplication = toNode.type == GsnNodeType.application;
      final bool fromIsMap = fromNode.type == GsnNodeType.map;
      final bool toIsMap = toNode.type == GsnNodeType.map;
      final bool fromIsSpecial = fromIsLambda || fromIsApplication || fromIsMap;
      final bool toIsSpecial = toIsLambda || toIsApplication || toIsMap;






      // ----------------------------------------------------
      // ケース1・2: 両方のノードが特殊ノード（Lambda/Application/Map）の場合
      // ----------------------------------------------------
      if (fromIsSpecial && toIsSpecial) {
          final fromRect = Rect.fromLTWH(fromNode.position.dx, fromNode.position.dy, fromNode.width, fromNode.height);
          final toRect   = Rect.fromLTWH(toNode.position.dx,   toNode.position.dy,   toNode.width,   toNode.height);

          // Application/Map が絡む場合: 役割（送り出し/受け取り）で接続点を決める
          if (fromIsApplication || fromIsMap) {
            startPoint = _getAppOrMapPoint(fromNode, fromRect, toNode, true);
          }
          if (toIsApplication || toIsMap) {
            endPoint = _getAppOrMapPoint(toNode, toRect, fromNode, false);
          }

          // Lambda 同士など Application/Map が絡まない場合: 最短距離で接続点を決める
          if (!fromIsApplication && !fromIsMap && !toIsApplication && !toIsMap) {
            final fromPoints = _getSpecialPoints(fromNode, fromRect);
            final toPoints   = _getSpecialPoints(toNode,   toRect);
            double minDist = double.infinity;
            startPoint = fromPoints.first;
            endPoint   = toPoints.first;
            for (final p1 in fromPoints) {
              for (final p2 in toPoints) {
                final d = (p1 - p2).distanceSquared;
                if (d < minDist) { minDist = d; startPoint = p1; endPoint = p2; }
              }
            }
          } else {
            // 役割ベースで片方が確定している場合、もう片方を距離で補完
            if (!fromIsApplication && !fromIsMap) {
              final fromPoints = _getSpecialPoints(fromNode, fromRect);
              startPoint = fromPoints.reduce((a, b) =>
                  (a - endPoint).distanceSquared < (b - endPoint).distanceSquared ? a : b);
            }
            if (!toIsApplication && !toIsMap) {
              final toPoints = _getSpecialPoints(toNode, toRect);
              endPoint = toPoints.reduce((a, b) =>
                  (a - startPoint).distanceSquared < (b - startPoint).distanceSquared ? a : b);
            }
          }

      } else if (fromIsSpecial || toIsSpecial) {

          // ----------------------------------------------------
          // ケース3: 片方のみが特殊ノードの場合
          // ----------------------------------------------------
          final fromRect = Rect.fromLTWH(fromNode.position.dx, fromNode.position.dy, fromNode.width, fromNode.height);
          final toRect   = Rect.fromLTWH(toNode.position.dx,   toNode.position.dy,   toNode.width,   toNode.height);

          if (fromIsApplication || fromIsMap) {
            // Application/Map が送り出し側（from） → 役割で接続点を決める
            startPoint = _getAppOrMapPoint(fromNode, fromRect, toNode, true);
            // RecordLabel/RecordAccess は中央線（topCenter）で受け取る
            if (_usesLineCenterConnection(toNode)) {
              endPoint = toRect.topCenter;
            // Map の引数（右端から伸びる）→ L字折れ線で引数の上辺中央へ
            } else if (fromIsMap &&
                !_callableTypes.contains(toNode.type) &&
                startPoint.dx >= fromRect.center.dx) {
              endPoint = toRect.topCenter;
              // 折れ点: Map右端と同じy、引数のcenter.dxの真上で折れて垂直に下りる
              _bend1 = Offset(toRect.center.dx, startPoint.dy);
              _bend2 = null; // 折れ点は1つだけ（水平→垂直の2セグメント）
            } else {
              endPoint = _getNearestPointOnRect(toRect, startPoint);
            }
          } else if (toIsApplication || toIsMap) {
            // Application/Map が受け取り側（to） → 役割で接続点を決める
            endPoint   = _getAppOrMapPoint(toNode, toRect, fromNode, false);
            // RecordLabel/RecordAccess は中央線（bottomCenter）から送り出す
            startPoint = _usesLineCenterConnection(fromNode)
                ? fromRect.bottomCenter
                : _getNearestPointOnRect(fromRect, endPoint);
          } else {
            // Lambda が特殊ノード → 最短距離で接続点を決める
            GsnNode specialNode = fromIsLambda ? fromNode : toNode;
            GsnNode otherNode   = fromIsLambda ? toNode   : fromNode;
            final specialRect   = fromIsLambda ? fromRect : toRect;
            final otherRect     = fromIsLambda ? toRect   : fromRect;

            final points = _getSpecialPoints(specialNode, specialRect);
            final closestPt = points.reduce((a, b) =>
                (a - otherRect.center).distanceSquared <
                        (b - otherRect.center).distanceSquared
                    ? a
                    : b);

            if (specialNode == fromNode) {
              startPoint = closestPt;
              endPoint   = _getNearestPointOnRect(otherRect, closestPt);
            } else {
              startPoint = _getNearestPointOnRect(otherRect, closestPt);
              endPoint   = closestPt;
            }
          }

      } else {
          // ----------------------------------------------------
          // ケース4: 通常ノード同士の接続（GSN要素など）
          // ----------------------------------------------------
          final fromRect = Rect.fromLTWH(
            fromNode.position.dx,
            fromNode.position.dy,
            fromNode.width,
            fromNode.height,
          );
          final toRect = Rect.fromLTWH(
            toNode.position.dx,
            toNode.position.dy,
            toNode.width,
            toNode.height,
          );



          // Context / Assumption / Justification は横からエッジを繋ぐ
          // Contextがfromノードより右にあれば右辺→左辺、左なら左辺→右辺
          final toIsPlainSide = _sideAttachedTypes.contains(toNode.type);
          final fromIsPlainSide = _sideAttachedTypes.contains(fromNode.type);

          // ★追加(Defeater): DefeaterはGoal/Strategyに「アタッチされる側(=to)」のときだけ横方向に繋ぐ。
          // Defeaterから自分の反論(Rebuttal)チェーンの子へ向かうエッジ（Defeaterがfrom側）は
          // ここでは対象にせず、下のelse節（通常の縦方向接続）に流す。
          // これによりDefeater自身は横付け、その下の子は普通の親子接続、という描き分けができる。
          final toIsDefeaterAttach = toNode.type == GsnNodeType.defeater;

          final isHorizontalSideEdge = toIsPlainSide || fromIsPlainSide || toIsDefeaterAttach;
          // sideIsTo: 「横に付く側」がto/fromのどちらか（Context等の逆順クリックにも対応するため据え置き）
          final sideIsTo = toIsPlainSide || toIsDefeaterAttach;

          if (isHorizontalSideEdge) {
            // どちらが横付け要素かを判断して、横方向に接続する
            final contextRect  = sideIsTo ? toRect   : fromRect;
            final goalRect     = sideIsTo ? fromRect : toRect;

            // 横付け要素がGoalより右にあるか左にあるかで接続辺を決める
            if (contextRect.center.dx >= goalRect.center.dx) {
              // 右側 → Goalの右辺 → 横付け要素の左辺
              startPoint = sideIsTo ? goalRect.centerRight    : contextRect.centerRight;
              endPoint   = sideIsTo ? contextRect.centerLeft  : goalRect.centerLeft;
            } else {
              // 左側 → Goalの左辺 → 横付け要素の右辺
              startPoint = sideIsTo ? goalRect.centerLeft     : contextRect.centerLeft;
              endPoint   = sideIsTo ? contextRect.centerRight : goalRect.centerRight;
            }
          } else {
            // スタート地点：fromNodeの真ん中下
            // GSN v3 の Choice: 親の下の菱形から各子へ線を分ける
            final diamondTop = _choiceDiamondTop(fromNode);
            if (diamondTop != null) {
              startPoint = diamondTop.translate(0, _choiceDiamondSize.height);
              choiceParents.add(fromNode);
            } else {
              startPoint = fromRect.bottomCenter;
            }

            // エンド地点：toNodeの真ん中上
            endPoint = toRect.topCenter;
          }
      }


      // 矢印の向きは最後のセグメントの方向で決める
      final Offset arrowFrom = _bend2 ?? _bend1 ?? startPoint;
      final Offset direction = (endPoint - arrowFrom);
      final double distance = direction.distance;
      final Offset normalizedDirection =
          distance == 0 ? Offset.zero : direction / distance;

      final Offset arrowPoint =
          endPoint - normalizedDirection * (isSelected ? 3 : 2);
      const double arrowSize = 9.0;
      final Offset arrowBase = arrowPoint - normalizedDirection * arrowSize;
      // 白抜きの矢じりの中を線が通らないよう、線は矢じりの底辺で止める
      // Record から値を取り出す線（二重線）も、矢じりの脇から線がはみ出さないよう底辺で止める
      final isRecordAccess = edge.recordLink == RecordLink.access;
      final Offset lineEnd =
          isInContextOf || isRecordAccess ? arrowBase : endPoint;

      // 線を描画（Map引数はL字折れ線、それ以外は直線）
      // ★追加(Dialectic): challengesエッジは破線で描画する
      if (isRecordAccess) {
        _drawDoubleLine(
            canvas,
            [startPoint, if (_bend1 != null) _bend1, if (_bend2 != null) _bend2, lineEnd],
            paint);
      } else if (_bend1 != null) {
        // L字折れ線: startPoint → bend1 → (bend2 →) endPoint
        final path = Path()
          ..moveTo(startPoint.dx, startPoint.dy)
          ..lineTo(_bend1!.dx, _bend1!.dy);
        if (_bend2 != null) path.lineTo(_bend2!.dx, _bend2!.dy);
        path.lineTo(lineEnd.dx, lineEnd.dy);
        if (isChallenge) {
          _drawDashedPath(canvas, path, paint..style = PaintingStyle.stroke);
        } else {
          canvas.drawPath(path, paint..style = PaintingStyle.stroke);
        }
      } else if (isChallenge) {
        final path = Path()
          ..moveTo(startPoint.dx, startPoint.dy)
          ..lineTo(lineEnd.dx, lineEnd.dy);
        _drawDashedPath(canvas, path, paint..style = PaintingStyle.stroke);
      } else {
        canvas.drawLine(startPoint, lineEnd, paint);
      }

      final Offset side =
          Offset(-normalizedDirection.dy, normalizedDirection.dx) * (arrowSize / 2);
      final Path arrowPath = Path()
        ..moveTo(arrowPoint.dx, arrowPoint.dy)
        ..lineTo((arrowBase + side).dx, (arrowBase + side).dy)
        ..lineTo((arrowBase - side).dx, (arrowBase - side).dy)
        ..close();
      // Map と Lambda は関数を表す記号で、線は「つながっている」ことだけを示すので矢じりを付けない
      final noArrowHead = toNode.type == GsnNodeType.map ||
          toNode.type == GsnNodeType.lambda;
      if (noArrowHead) {
        // 描かない
      } else if (isInContextOf) {
        canvas.drawPath(
            arrowPath,
            Paint()
              ..color = paint.color
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1.5);
      } else {
        canvas.drawPath(arrowPath, paint..style = PaintingStyle.fill);
      }

      // GSN v3 の Multiplicity（黒丸）/ Optionality（白丸）: 矢じりのすぐ手前に丸を置く
      if (edge.multiplicity != EdgeMultiplicity.none && distance > 0) {
        const double r = 5;
        final ballCenter = arrowBase - normalizedDirection * (r + 2);
        _paintMultiplicityBall(canvas, ballCenter, r, edge.multiplicity,
            paint.color, edge.cardinality);
      }

      // GSN v3 1:5.2.1 の ACP: 線の途中（親寄り）に黒い四角と識別子
      if (edge.acp.isNotEmpty && distance > 0) {
        final segStart = _bend2 ?? _bend1 ?? startPoint;
        final at = Offset.lerp(startPoint, segStart == startPoint ? endPoint : segStart, 0.4)!;
        const double half = 5;
        canvas.drawRect(Rect.fromCenter(center: at, width: half * 2, height: half * 2),
            Paint()..color = paint.color);
        _paintSmallLabel(canvas, edge.acp, at + const Offset(half + 4, 0));
      }

      // Record のキー名: 最後の区間の真ん中に、線にかからないよう脇へ離して書く。空なら赤で促す
      if (edge.recordLink != RecordLink.none && distance > 0) {
        final mid = Offset.lerp(arrowFrom, arrowBase, 0.5)!;
        final key = edge.recordKey;
        final (anchor, vAlign) = _recordKeyPlacement(
            mid, normalizedDirection, isRecordAccess ? 9 : 7);
        _paintSmallLabel(canvas, key.isEmpty ? 'キー名なし' : key, anchor,
            color: key.isEmpty ? Colors.red.shade700 : Colors.black,
            italic: false,
            vAlign: vAlign);
      }
    }

    for (final parent in choiceParents) {
      _paintChoice(canvas, parent);
    }
  }

  static void _paintMultiplicityBall(Canvas canvas, Offset center, double r,
      EdgeMultiplicity m, Color color, String label) {
    if (m == EdgeMultiplicity.many) {
      canvas.drawCircle(center, r, Paint()..color = color);
    } else {
      canvas.drawCircle(center, r, Paint()..color = Colors.white);
      canvas.drawCircle(
          center,
          r,
          Paint()
            ..color = color
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5);
    }
    if (label.isEmpty) return;
    // 丸の右上に個数を書く（右下だと子の箱の下に隠れることがあるため）
    _paintSmallLabel(canvas, label, center + Offset(r + 3, -r - 2));
  }

  // ★追加(GSN v3 1:4.4): アーキテクチャ図のモジュールどうしの線。両端の矢じりは線ごとに選べ、
  // インタフェースの名前があれば、モジュールの縁に小さな四角とその名前を描く。
  static void _paintModuleLink(Canvas canvas, Offset from, Offset to,
      GsnEdge edge, Color color, double width) {
    final d = to - from;
    if (d.distance == 0) return;
    final dir = d / d.distance;
    const double connector = 7;
    // インタフェースの四角があるときは、矢じりの先を四角の外側に置く
    final tail = edge.fromInterface.isNotEmpty ? from + dir * (connector / 2) : from;
    final head = edge.toInterface.isNotEmpty ? to - dir * (connector / 2) : to;
    canvas.drawLine(
        tail,
        head,
        Paint()
          ..color = color
          ..strokeWidth = width);
    _paintModuleLinkEnd(canvas, head, dir, edge.archHead, color);
    _paintModuleLinkEnd(canvas, tail, -dir, edge.archTail, color);
    final normal = Offset(-dir.dy, dir.dx);
    for (final (point, name) in [(from, edge.fromInterface), (to, edge.toInterface)]) {
      if (name.isEmpty) continue;
      final r = Rect.fromCenter(center: point, width: connector, height: connector);
      canvas.drawRect(r, Paint()..color = Colors.white);
      canvas.drawRect(
          r,
          Paint()
            ..color = color
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.2);
      final side = normal.dx < 0 ? -normal : normal;
      _paintSmallLabel(canvas, name, point + side * 8 + const Offset(2, 0));
    }
  }

  // 線の端 tip に、向き dir（tip へ向かう向き）の矢じりを描く
  static void _paintModuleLinkEnd(
      Canvas canvas, Offset tip, Offset dir, ModuleLinkEnd kind, Color color) {
    if (kind == ModuleLinkEnd.none) return;
    const double len = 11;
    final side = Offset(-dir.dy, dir.dx) * 5;
    Path head(Offset t) => Path()
      ..moveTo(t.dx, t.dy)
      ..lineTo((t - dir * len + side).dx, (t - dir * len + side).dy)
      ..lineTo((t - dir * len - side).dx, (t - dir * len - side).dy)
      ..close();
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.3;
    switch (kind) {
      case ModuleLinkEnd.supported:
        canvas.drawPath(head(tip), Paint()..color = color);
      case ModuleLinkEnd.context:
        canvas.drawPath(head(tip), Paint()..color = Colors.white);
        canvas.drawPath(head(tip), stroke);
      case ModuleLinkEnd.composite:
        // 開いた矢じりを 2 つ重ねる（≫）
        for (final t in [tip, tip - dir * 6]) {
          canvas.drawLine(t, t - dir * len + side, stroke);
          canvas.drawLine(t, t - dir * len - side, stroke);
        }
      case ModuleLinkEnd.none:
        break;
    }
  }

  // Choice: 親の下辺から菱形までの幹と、黒塗りの菱形、横の注記を描く
  static void _paintChoice(Canvas canvas, GsnNode parent) {
    final top = _choiceDiamondTop(parent)!;
    final stroke = Paint()
      ..color = Colors.black
      ..strokeWidth = 2;
    final trunkTop = Offset(top.dx, parent.position.dy + parent.height);
    canvas.drawLine(trunkTop, top, stroke);
    // GSN v3 2:8.1.6: 菱形の手前の印は、選んだ子の全体に対する個数
    if (parent.choiceMultiplicity != EdgeMultiplicity.none) {
      _paintMultiplicityBall(canvas, top.translate(0, -7), 5,
          parent.choiceMultiplicity, Colors.black, parent.choiceCardinality);
    }
    final w = _choiceDiamondSize.width / 2;
    final h = _choiceDiamondSize.height;
    final path = Path()
      ..moveTo(top.dx, top.dy)
      ..lineTo(top.dx + w, top.dy + h / 2)
      ..lineTo(top.dx, top.dy + h)
      ..lineTo(top.dx - w, top.dy + h / 2)
      ..close();
    canvas.drawPath(path, Paint()..color = Colors.black);
    final label = parent.choice ?? '';
    if (label.isNotEmpty) {
      _paintSmallLabel(canvas, label, top.translate(w + 6, h / 2));
    }
  }

  // 二重線（Record から値を取り出す線）。折れ線の各区間を左右にずらした 2 本で描く。
  // 折れ目では、隣の区間とのずれを埋めるよう区間を少し延ばす。
  static void _drawDoubleLine(Canvas canvas, List<Offset> points, Paint paint) {
    const double gap = 2.5;
    final line = Paint()
      ..color = paint.color
      ..strokeWidth = paint.strokeWidth > 2 ? 1.8 : 1.4
      ..style = PaintingStyle.stroke;
    for (var i = 0; i + 1 < points.length; i++) {
      final a = points[i];
      final b = points[i + 1];
      final d = b - a;
      if (d.distance == 0) continue;
      final dir = d / d.distance;
      final normal = Offset(-dir.dy, dir.dx) * gap;
      final head = i > 0 ? dir * gap : Offset.zero;
      final tail = i + 2 < points.length ? dir * gap : Offset.zero;
      for (final o in [normal, -normal]) {
        canvas.drawLine(a + o - head, b + o + tail, line);
      }
    }
  }

  // 線の印に添える小さな注記。anchor は文字の左端（縦方向は中央）
  // Record のキー名を置く位置。文字は線の右側に置き、線の傾きに合わせて上か下へ逃がす。
  // 戻り値は文字の左端の点と、文字をその点の上（-1）・中央（0）・下（1）のどこに置くか。
  //   縦に近い線: 右へ [gap] 離して中央
  //   右下がり（左上がり）の線: 右上へ離して、点より上に置く（線は右へ行くほど下にある）
  //   左下がり（右上がり）の線: 右下へ離して、点より下に置く（線は右へ行くほど上にある）
  //   横に近い線: 上へ離して、点より上に置く
  static (Offset, int) _recordKeyPlacement(Offset mid, Offset dir, double gap) {
    if (dir.dx.abs() < 0.2) return (mid + Offset(gap, 0), 0);
    if (dir.dy.abs() < 0.2) return (mid + Offset(-6, -gap * 0.6), -1);
    final d = gap * 0.75;
    return dir.dx * dir.dy > 0
        ? (mid + Offset(d, -d), -1)
        : (mid + Offset(d, d), 1);
  }

  static void _paintSmallLabel(Canvas canvas, String text, Offset anchor,
      {Color color = Colors.black, bool italic = true, int vAlign = 0}) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
            fontSize: 11,
            color: color,
            fontStyle: italic ? FontStyle.italic : FontStyle.normal),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final top = switch (vAlign) {
      < 0 => anchor.dy - tp.height,
      > 0 => anchor.dy,
      _ => anchor.dy - tp.height / 2,
    };
    final topLeft = Offset(anchor.dx, top);
    canvas.drawRect((topLeft & tp.size).inflate(1),
        Paint()..color = Colors.white.withOpacity(0.85));
    tp.paint(canvas, topLeft);
  }

  @override
  bool shouldRepaint(covariant GsnEdgePainter oldDelegate) =>
      oldDelegate.nodes != nodes ||
      oldDelegate.edges != edges ||
      oldDelegate.connectingId != connectingId ||
      oldDelegate.isRemovalMode != isRemovalMode;
}

// 値リスト（ValueList）ノード用のPainter。String と同じ色で、紙を重ねたように後ろにもう 1 枚描いて
// 値が複数あることを示す。
class ValueListPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final fillPaint = Paint()..color = Colors.yellow.shade100;
    final borderPaint = Paint()
      ..color = Colors.orange
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke;
    const d = 4.0;
    final back = Rect.fromLTWH(d, 0, size.width - d, size.height - d);
    final front = Rect.fromLTWH(0, d, size.width - d, size.height - d);
    for (final r in [back, front]) {
      canvas.drawRect(r, fillPaint);
      canvas.drawRect(r, borderPaint);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

// 文字(String)ノード用のPainter
class StringLiteralPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    // 背景を薄い黄色にしてデータっぽさを出す
    final fillPaint = Paint()..color = Colors.yellow.shade100;
    // 枠線はオレンジ色
    final borderPaint = Paint()
      ..color = Colors.orange
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke;

    final rect = Rect.fromLTWH(0, 0, size.width, size.height);
    canvas.drawRect(rect, fillPaint);
    canvas.drawRect(rect, borderPaint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class ParallelogramPainter extends CustomPainter {
  final Color color;
  ParallelogramPainter(this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    final borderPaint = Paint()..color = Colors.black..strokeWidth = 1..style = PaintingStyle.stroke;
    final offset = size.width * 0.2;
    final path = Path()
      ..moveTo(offset, 0)
      ..lineTo(size.width, 0)
      ..lineTo(size.width - offset, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(path, paint);
    canvas.drawPath(path, borderPaint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class RoundedRectPainter extends CustomPainter {
  final Color color;
  final double radius;
  RoundedRectPainter(this.color, this.radius);

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    final borderPaint = Paint()..color = Colors.black..strokeWidth = 1..style = PaintingStyle.stroke;
    final rect = RRect.fromRectAndRadius(
      Rect.fromLTWH(0, 0, size.width, size.height),
      Radius.circular(radius),
    );
    canvas.drawRRect(rect, paint);
    canvas.drawRRect(rect, borderPaint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class EvidencePainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    // 白い塗りつぶしのPaintオブジェクト
    final fillPaint = Paint()..color = Colors.white;
    // 黒い枠線のPaintオブジェクト
    final borderPaint = Paint()
      ..color = Colors.black
      ..strokeWidth = 1
      ..style = PaintingStyle.stroke; // スタイルをstroke（線のみ）に設定

    // 描画する矩形
    final rect = Rect.fromLTWH(0, 0, size.width, size.height);

    // まず白い円（楕円）を塗りつぶして描画
    canvas.drawOval(rect, fillPaint);
    // 次にその上に黒い枠線を描画
    canvas.drawOval(rect, borderPaint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

// Assumption('A')・Justification('J')共用のPainter。
// GSN標準では楕円に右下の丸バッジで注記を付けて区別する。
class AnnotatedOvalPainter extends CustomPainter {
  final Color color;
  final String letter;
  AnnotatedOvalPainter(this.color, this.letter);

  @override
  void paint(Canvas canvas, Size size) {
    final fillPaint = Paint()..color = color;
    final borderPaint = Paint()
      ..color = Colors.black
      ..strokeWidth = 1
      ..style = PaintingStyle.stroke;

    final rect = Rect.fromLTWH(0, 0, size.width, size.height);
    canvas.drawOval(rect, fillPaint);
    canvas.drawOval(rect, borderPaint);

    const badgeRadius = 9.0;
    final badgeCenter =
        Offset(size.width - badgeRadius - 2, size.height - badgeRadius - 2);
    canvas.drawCircle(badgeCenter, badgeRadius, Paint()..color = Colors.white);
    canvas.drawCircle(badgeCenter, badgeRadius, borderPaint);

    final textPainter = TextPainter(
      text: TextSpan(
        text: letter,
        style: const TextStyle(
            color: Colors.black, fontSize: 11, fontWeight: FontWeight.bold),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    textPainter.paint(
      canvas,
      badgeCenter - Offset(textPainter.width / 2, textPainter.height / 2),
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) =>
      oldDelegate is! AnnotatedOvalPainter ||
      oldDelegate.color != color ||
      oldDelegate.letter != letter;
}

// ★追加(Defeater): Confidence Argument対応。Goal/Strategyへの疑義(反論)を示す六角形。
// 「警告・要注意」を表す色（赤系）にして、支持側の要素（Evidence/Assumption等）と一目で区別できるようにする。
// ★変更(Dialectic): GSN v3のDialectic拡張が言う2つの状態を見た目で区別する。
// backed=true  → defeated（Evidence等の裏付けを伴う主張による疑義。無効化が確定）: 実線・濃い赤・「!」
// backed=false → inDoubt   （Undeveloped=未対応な主張による疑義。要検討）: 破線・薄い赤・「?」
class DefeaterPainter extends CustomPainter {
  final bool backed;
  DefeaterPainter({this.backed = false});

  @override
  void paint(Canvas canvas, Size size) {
    final fillPaint = Paint()
      ..color = backed ? Colors.red.shade200 : Colors.red.shade50;
    final borderPaint = Paint()
      ..color = Colors.red.shade900
      ..strokeWidth = backed ? 2.0 : 1.2
      ..style = PaintingStyle.stroke;

    final w = size.width;
    final h = size.height;
    final cut = w * 0.18; // 六角形の斜め辺の切り欠き幅

    final path = Path()
      ..moveTo(cut, 0)
      ..lineTo(w - cut, 0)
      ..lineTo(w, h / 2)
      ..lineTo(w - cut, h)
      ..lineTo(cut, h)
      ..lineTo(0, h / 2)
      ..close();

    canvas.drawPath(path, fillPaint);
    if (backed) {
      canvas.drawPath(path, borderPaint);
    } else {
      _drawDashedPath(canvas, path, borderPaint);
    }

    // 状態バッジ（右下の丸に "!" / "?"）
    const badgeRadius = 9.0;
    final badgeCenter = Offset(w - badgeRadius - 2, h - badgeRadius - 2);
    canvas.drawCircle(badgeCenter, badgeRadius, Paint()..color = Colors.white);
    canvas.drawCircle(badgeCenter, badgeRadius, borderPaint..style = PaintingStyle.stroke);

    final textPainter = TextPainter(
      text: TextSpan(
        text: backed ? '!' : '?',
        style: TextStyle(
            color: Colors.red.shade900,
            fontSize: 12,
            fontWeight: FontWeight.bold),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    textPainter.paint(
      canvas,
      badgeCenter - Offset(textPainter.width / 2, textPainter.height / 2),
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) =>
      oldDelegate is! DefeaterPainter || oldDelegate.backed != backed;
}

// ★追加(PGSN v0.0.4): 未展開の印（GSN規格のUndeveloped）。ノード下辺の中央に上の頂点を接する小さな菱形。
// 評価用Python(build_gsn.py)の UNDEVELOPED_MARKER_H と高さを揃えること。
const Size _undevelopedMarkerSize = Size(20, 14);

// ★追加(GSN v3 パターン拡張): 未具体化の印（Uninstantiated）。ノード下辺の中央に上の頂点を接する白抜きの三角。
// PGSNでは説明文の "{変数名}" が評価時に置き換わる（build_gsn.py の process_description）ので、
// GSNの要素のうち説明文に "{...}" を含むものを「未具体化」とみなして印を付ける。
// 変数ノード（X）は要素そのものが評価時に置き換わる穴なので、常に「未具体化」とみなす。
// 評価結果に印が残っていれば、値が渡されず置き換わらなかったことを表す。
const Size _uninstantiatedMarkerSize = Size(16, 12);
final RegExp _placeholderPattern = RegExp(r'\{[^{}]+\}');
const Set<GsnNodeType> _gsnElementTypes = {
  GsnNodeType.goal,
  GsnNodeType.strategy,
  GsnNodeType.evidence,
  GsnNodeType.context,
  GsnNodeType.assumption,
  GsnNodeType.justification,
  GsnNodeType.defeater,
  GsnNodeType.awayGoal,
  GsnNodeType.awaySolution,
  GsnNodeType.awayContext,
  GsnNodeType.awayAssumption,
  GsnNodeType.awayJustification,
};

bool _isUninstantiated(GsnNode node) =>
    node.type == GsnNodeType.x ||
    (_gsnElementTypes.contains(node.type) && _placeholderPattern.hasMatch(node.label));

// 以前の図では、未展開を Goal / Strategy / Defeater の下に繋いだ独立のノード（大きな菱形）で表していた。
// 読み込むときに、Goal / Strategy の下のものは親の「未展開」の印に置き換え、Defeater の下のものは消す
// （Defeater は子が無ければ未対応の反証になるので、菱形があっても無くても評価の意味は同じ）。
// 説明を書き換えたもの、子を持つもの、それ以外のノードの下にあるものはノードのまま残す。
void _absorbUndevelopedNodes(List<GsnNode> nodes, List<GsnEdge> edges) {
  final byId = {for (final n in nodes) n.id: n};
  final absorbed = <int>{};
  for (final n in nodes) {
    if (n.type != GsnNodeType.undeveloped) continue;
    final label = n.label.trim();
    if (label.isNotEmpty && label != GsnNode._gsnTypeName(GsnNodeType.undeveloped)) continue;
    if (edges.any((e) => e.fromId == n.id)) continue;
    final parents = [
      for (final e in edges)
        if (e.toId == n.id) byId[e.fromId]
    ];
    if (parents.isEmpty ||
        parents.any((p) =>
            p == null ||
            (p.type != GsnNodeType.goal &&
                p.type != GsnNodeType.strategy &&
                p.type != GsnNodeType.defeater))) {
      continue;
    }
    for (final p in parents) {
      if (p!.type != GsnNodeType.defeater) p.undeveloped = true;
    }
    absorbed.add(n.id);
  }
  nodes.removeWhere((n) => absorbed.contains(n.id));
  edges.removeWhere((e) => absorbed.contains(e.fromId) || absorbed.contains(e.toId));
}

// ★追加(GSN v3 構造の抽象化): Choice の黒い菱形。親の下辺の印（三角・菱形）のさらに下に置き、
// 親の下辺からここまでを幹、菱形の下の頂点から各子へ線を分ける。
const Size _choiceDiamondSize = Size(14, 18);
const double _choiceTrunkLength = 16;

// Choice を付けた要素の、菱形の上の頂点。Choice が無ければ null。
Offset? _choiceDiamondTop(GsnNode n) {
  if (n.choice == null) return null;
  // 幹に丸の印を付けるときは、丸が入るよう幹を長くする
  final trunk = _choiceTrunkLength +
      (n.choiceMultiplicity == EdgeMultiplicity.none ? 0 : 12);
  return Offset(n.position.dx + n.width / 2,
      n.position.dy + n.height + _nodeMarkersHeight(n) + trunk);
}

// ★追加(GSN v3): 下辺の中央に付ける印のうち、未具体化の三角を重ねられる土台の印。
// GSN v3 では印を上下に並べず、三角を土台に重ねて 1 つの記号にする
// （未展開＋未具体化 1:3.3、契約で支える予定＋未具体化 1:4.2、ACP＋未具体化 1:5.2.2）。
enum _BaseMarker { undeveloped, contract, acp }

const Size _contractMarkerSize = Size(20, 14);
const Size _acpMarkerSize = Size(12, 12);

List<_BaseMarker> _baseMarkers(GsnNode node) => [
      if (node.undeveloped) _BaseMarker.undeveloped,
      if (node.contractPending) _BaseMarker.contract,
      if (node.acp.isNotEmpty) _BaseMarker.acp,
    ];

double _baseMarkerHeight(_BaseMarker m) => switch (m) {
      _BaseMarker.undeveloped => _undevelopedMarkerSize.height,
      _BaseMarker.contract => _contractMarkerSize.height,
      _BaseMarker.acp => _acpMarkerSize.height + 2,
    };

// ノード下辺から下に描く印の高さの合計（PDFの外接矩形の計算に使う）
double _nodeMarkersHeight(GsnNode node) {
  final bases = _baseMarkers(node);
  if (bases.isEmpty) {
    return _isUninstantiated(node) ? _uninstantiatedMarkerSize.height : 0;
  }
  return bases.fold(0.0, (h, m) => h + _baseMarkerHeight(m));
}

final Paint _markerFillPaint = Paint()..color = Colors.white;
final Paint _markerStrokePaint = Paint()
  ..color = Colors.black
  ..strokeWidth = 1.5
  ..style = PaintingStyle.stroke;

// 下辺の中央に印を描く。未具体化の三角は、土台の印（未展開・契約で支える予定・ACP）があれば
// 最初の土台に重ね、なければ三角だけを描く。土台が 2 つ以上あるとき（本来は無い組み合わせ）は縦に並べる。
void _paintNodeMarkers(Canvas canvas, GsnNode node) {
  if (_awayTargetTypes.containsValue(node.type) && node.public) {
    _paintPublicMarker(canvas, node);
  }
  var top = Offset(node.position.dx + node.width / 2, node.position.dy + node.height);
  final uninstantiated = _isUninstantiated(node);
  final bases = _baseMarkers(node);
  if (bases.isEmpty) {
    if (uninstantiated) _paintUninstantiatedMarker(canvas, top);
    return;
  }
  var overlay = uninstantiated;
  for (final m in bases) {
    switch (m) {
      case _BaseMarker.undeveloped:
        _paintUndevelopedMarker(canvas, top, overlay: overlay);
      case _BaseMarker.contract:
        _paintContractMarker(canvas, top, overlay: overlay);
      case _BaseMarker.acp:
        _paintAcpMarker(canvas, top, node.acp, overlay: overlay);
    }
    overlay = false;
    top = top.translate(0, _baseMarkerHeight(m));
  }
}

// ★追加(GSN v3 1:4.2): 「契約で支える予定」の印。契約の記号（左上と右下に小さな四角の付いた箱）を小さく描く。
// 未具体化と重ねるときは箱の中に三角を描く。
void _paintContractMarker(Canvas canvas, Offset top, {bool overlay = false}) {
  final w = _contractMarkerSize.width;
  final left = top.dx - w / 2;
  final body = Rect.fromLTWH(left, top.dy + 3, w, 8);
  final tab = Rect.fromLTWH(left, top.dy, 7, 3);
  final foot = Rect.fromLTWH(left + w - 7, top.dy + 11, 7, 3);
  for (final r in [tab, foot, body]) {
    canvas.drawRect(r, _markerFillPaint);
    canvas.drawRect(r, _markerStrokePaint..strokeWidth = 1.2);
  }
  _markerStrokePaint.strokeWidth = 1.5;
  if (overlay) {
    final path = Path()
      ..moveTo(top.dx, body.top)
      ..lineTo(top.dx + w / 2 - 1, body.bottom)
      ..lineTo(top.dx - w / 2 + 1, body.bottom)
      ..close();
    canvas.drawPath(path, _markerStrokePaint..strokeWidth = 1.2);
    _markerStrokePaint.strokeWidth = 1.5;
  }
}

// ★追加(GSN v3 1:5.2.2): 要素に付ける ACP。黒い四角と、その右に識別子。
// 未具体化と重ねるときは四角の上半分に白い三角を描く。
void _paintAcpMarker(Canvas canvas, Offset top, String acp, {bool overlay = false}) {
  final sq = Rect.fromLTWH(top.dx - _acpMarkerSize.width / 2, top.dy + 1,
      _acpMarkerSize.width, _acpMarkerSize.height);
  canvas.drawRect(sq, Paint()..color = Colors.black);
  if (overlay) {
    final path = Path()
      ..moveTo(sq.center.dx, sq.top + 1)
      ..lineTo(sq.right - 1, sq.center.dy)
      ..lineTo(sq.left + 1, sq.center.dy)
      ..close();
    canvas.drawPath(path, Paint()..color = Colors.white);
  }
  GsnEdgePainter._paintSmallLabel(
      canvas, acp, Offset(sq.right + 4, sq.center.dy));
}

// ★追加(GSN v3 モジュール拡張): 公開の印。要素の右上の内側に、モジュールの印（タブ付きの小さな箱）を描く。
void _paintPublicMarker(Canvas canvas, GsnNode node) {
  final x = node.position.dx + node.width - 18;
  final y = node.position.dy + 5;
  final body = Rect.fromLTWH(x, y + 2, 12, 8);
  final tab = Rect.fromLTWH(x, y, 5, 2);
  canvas.drawRect(body, _markerFillPaint);
  canvas.drawRect(tab, _markerFillPaint);
  canvas.drawRect(body, _markerStrokePaint);
  canvas.drawRect(tab, _markerStrokePaint);
}

void _paintUninstantiatedMarker(Canvas canvas, Offset top) {
  final w = _uninstantiatedMarkerSize.width / 2;
  final h = _uninstantiatedMarkerSize.height;
  final path = Path()
    ..moveTo(top.dx, top.dy)
    ..lineTo(top.dx + w, top.dy + h)
    ..lineTo(top.dx - w, top.dy + h)
    ..close();
  canvas.drawPath(path, _markerFillPaint);
  canvas.drawPath(path, _markerStrokePaint);
}

// 未展開の菱形。未具体化と重ねるときは菱形の中央に横線を引き、上半分を三角に見せる（1:3.3 表 1:3-2）。
void _paintUndevelopedMarker(Canvas canvas, Offset top, {bool overlay = false}) {
  final w = _undevelopedMarkerSize.width / 2;
  final h = _undevelopedMarkerSize.height;
  final path = Path()
    ..moveTo(top.dx, top.dy)
    ..lineTo(top.dx + w, top.dy + h / 2)
    ..lineTo(top.dx, top.dy + h)
    ..lineTo(top.dx - w, top.dy + h / 2)
    ..close();
  canvas.drawPath(path, _markerFillPaint);
  canvas.drawPath(path, _markerStrokePaint);
  if (overlay) {
    canvas.drawLine(Offset(top.dx - w, top.dy + h / 2),
        Offset(top.dx + w, top.dy + h / 2), _markerStrokePaint);
  }
}

// 上の Lambda の変数に無い "{名前}" を書いた要素に、赤い三角と、ノードの下に短い説明を描く。
// 評価しても置き換わらずに残る（書き間違いのことが多い）ので、評価の前に気づけるようにする。
void _paintUnknownPlaceholderWarning(Canvas canvas, GsnNode node, List<String> names) {
  final top = Offset(node.position.dx + node.width / 2, node.position.dy + node.height);
  if (_baseMarkers(node).isEmpty) {
    final w = _uninstantiatedMarkerSize.width / 2;
    final h = _uninstantiatedMarkerSize.height;
    final path = Path()
      ..moveTo(top.dx, top.dy)
      ..lineTo(top.dx + w, top.dy + h)
      ..lineTo(top.dx - w, top.dy + h)
      ..close();
    canvas.drawPath(path, Paint()..color = Colors.red.shade100);
    canvas.drawPath(
        path,
        Paint()
          ..color = Colors.red.shade700
          ..strokeWidth = 1.5
          ..style = PaintingStyle.stroke);
  }
  final tp = TextPainter(
    text: TextSpan(
      text: '${names.map((x) => '{$x}').join(' ')} は上の Lambda の変数にありません',
      style: TextStyle(fontSize: 11, color: Colors.red.shade700, fontWeight: FontWeight.bold),
    ),
    textDirection: TextDirection.ltr,
    maxLines: 2,
  )..layout(maxWidth: max(node.width + 80, 160));
  final at = Offset(top.dx - tp.width / 2, top.dy + _nodeMarkersHeight(node) + 2);
  // 線と重なっても読めるように、文字の後ろに白い下地を敷く
  canvas.drawRRect(
      RRect.fromRectAndRadius(
          (at & tp.size).inflate(3), const Radius.circular(4)),
      Paint()..color = Colors.white.withValues(alpha: 0.9));
  tp.paint(canvas, at);
}

// ノードの上に未具体化・未展開の印を重ねて描く（エディタと評価結果ビューアで共用）
class _NodeMarkerPainter extends CustomPainter {
  final List<GsnNode> nodes;

  /// 上の Lambda の変数に無い "{名前}" を持つ要素（エディタだけ。unknownPlaceholders の結果）
  final Map<int, List<String>> unknownNames;
  _NodeMarkerPainter(this.nodes, {this.unknownNames = const {}});

  @override
  void paint(Canvas canvas, Size size) {
    for (final n in nodes) {
      _paintNodeMarkers(canvas, n);
      final unknown = unknownNames[n.id];
      if (unknown != null) _paintUnknownPlaceholderWarning(canvas, n, unknown);
    }
  }

  // エディタではノードのリストを使い回したまま説明文や位置だけが変わるので、毎回描き直す
  @override
  bool shouldRepaint(covariant _NodeMarkerPainter oldDelegate) => true;
}

// 評価結果の背景: 「参照先を差し込んで評価」で差し込んだ部分を破線の枠で囲み、
// 左上に参照先のモジュール名を書いてからエッジを描く。PDF にも同じものを出す。
class _ResultBackgroundPainter extends CustomPainter {
  final List<GsnNode> nodes;
  final List<GsnEdge> edges;
  _ResultBackgroundPainter(this.nodes, this.edges);

  // 評価結果の兄弟の部分木は横に 20 しか空かないので、隣の枠と重ならないよう横の余白は小さくする
  static const _padX = 6.0;
  static const _padY = 10.0;
  static const _tabHeight = 18.0;

  @override
  void paint(Canvas canvas, Size size) {
    for (final frame in inlinedFrames(nodes, edges)) {
      _paintFrame(canvas, frame.$1, frame.$2);
    }
    GsnEdgePainter(nodes, edges).paint(canvas, size);
  }

  void _paintFrame(Canvas canvas, Rect area, String module) {
    final rect = Rect.fromLTRB(area.left - _padX, area.top - _padY,
        area.right + _padX, area.bottom + _padY);
    final color = Colors.orange.shade800;
    canvas.drawRRect(RRect.fromRectAndRadius(rect, const Radius.circular(6)),
        Paint()..color = Colors.orange.shade50.withValues(alpha: 0.35));
    _drawDashedPath(
      canvas,
      Path()..addRRect(RRect.fromRectAndRadius(rect, const Radius.circular(6))),
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2,
    );
    final text = TextPainter(
      text: TextSpan(
        text: module,
        style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: color),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: max(40.0, rect.width - 8));
    final tab = Rect.fromLTWH(
        rect.left, rect.top - _tabHeight, text.width + 12, _tabHeight);
    canvas.drawRRect(
        RRect.fromRectAndCorners(tab,
            topLeft: const Radius.circular(4), topRight: const Radius.circular(4)),
        Paint()..color = Colors.orange.shade100);
    canvas.drawRRect(
        RRect.fromRectAndCorners(tab,
            topLeft: const Radius.circular(4), topRight: const Radius.circular(4)),
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.2);
    text.paint(canvas, Offset(tab.left + 6, tab.top + (_tabHeight - text.height) / 2));
  }

  @override
  bool shouldRepaint(covariant _ResultBackgroundPainter old) =>
      old.nodes != nodes || old.edges != edges;
}

/// 差し込んだ部分ごとに、その一番上の要素から下にある要素を囲む矩形と、参照先のモジュール名を返す。
/// 差し込んだ部分の中にさらに差し込んだ部分があれば、それも別の枠になる（外側の枠の内側に入る）。
List<(Rect, String)> inlinedFrames(List<GsnNode> nodes, List<GsnEdge> edges) {
  final byId = {for (final n in nodes) n.id: n};
  final children = <int, List<int>>{};
  for (final e in edges) {
    children.putIfAbsent(e.fromId, () => []).add(e.toId);
  }
  final frames = <(Rect, String)>[];
  for (final root in nodes.where((n) => n.inlinedFrom.isNotEmpty)) {
    final seen = <int>{root.id};
    final stack = [root.id];
    Rect? area;
    while (stack.isNotEmpty) {
      final n = byId[stack.removeLast()];
      if (n == null) continue;
      final r = Rect.fromLTWH(n.position.dx, n.position.dy, n.width,
          n.height + _nodeMarkersHeight(n));
      area = area == null ? r : area.expandToInclude(r);
      for (final c in children[n.id] ?? const <int>[]) {
        if (seen.add(c)) stack.add(c);
      }
    }
    frames.add((area!, root.inlinedFrom));
  }
  return frames;
}

// ★追加(GSN v3 モジュール拡張): Away 要素。参照先の要素と同じ形の下に帯を付け、
// 帯にモジュールの印と参照先のモジュール名を書く。説明文は帯より上の部分の中央に描く。
class AwayElementPainter extends CustomPainter {
  final GsnNodeType type;
  final String label;
  final String module;
  // 評価結果で参照先を確かめたときの状態（帯の色と文で示す）。編集中は null。
  final AwayStatus? status;
  final bool isPalette;
  AwayElementPainter(
      {required this.type,
      required this.label,
      required this.module,
      this.status,
      this.isPalette = false});

  static const double bandHeight = 18;

  @override
  void paint(Canvas canvas, Size size) {
    final band = min(bandHeight, size.height / 2);
    final body = Rect.fromLTWH(0, 0, size.width, size.height - band);
    final bandRect = Rect.fromLTWH(0, size.height - band, size.width, band);
    final border = Paint()
      ..color = Colors.black
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;

    _paintBody(canvas, body);
    final bandColor = switch (status) {
      AwayStatus.ok => Colors.green.shade100,
      null || AwayStatus.notChecked => Colors.grey.shade200,
      _ => Colors.red.shade100,
    };
    canvas.drawRect(bandRect, Paint()..color = bandColor);
    canvas.drawRect(bandRect, border);

    // モジュールの印（タブ付きの小さな箱）
    final iconTop = bandRect.top + (band - 8) / 2;
    final iconPaint = Paint()
      ..color = Colors.black54
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    canvas.drawRect(Rect.fromLTWH(6, iconTop + 2, 10, 6), iconPaint);
    canvas.drawRect(Rect.fromLTWH(6, iconTop, 4, 2), iconPaint);

    if (!isPalette) {
      final moduleTp = TextPainter(
        text: TextSpan(
          text: module.isEmpty ? 'モジュール未設定' : module,
          style: TextStyle(
              fontSize: 10,
              color: module.isEmpty ? Colors.black38 : Colors.black87),
        ),
        maxLines: 1,
        ellipsis: '…',
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: max(0.0, size.width - (status == null ? 26 : 40)));
      moduleTp.paint(canvas,
          Offset(20, bandRect.top + (band - moduleTp.height) / 2));
      if (status != null) _paintStatusIcon(canvas, bandRect, status!);
    }

    if (label.isNotEmpty) {
      final tp = TextPainter(
        text: TextSpan(
          text: label,
          style: TextStyle(
              fontSize: isPalette ? 10 : 12,
              fontWeight: FontWeight.bold,
              color: Colors.black),
        ),
        textAlign: TextAlign.center,
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: max(0.0, size.width - (_isOval ? 32 : 16)));
      canvas.save();
      canvas.clipRect(body);
      tp.paint(canvas,
          Offset((size.width - tp.width) / 2, (body.height - tp.height) / 2));
      canvas.restore();
    }
  }

  bool get _isOval =>
      type == GsnNodeType.awaySolution ||
      type == GsnNodeType.awayAssumption ||
      type == GsnNodeType.awayJustification;

  // 帯より上の部分に、参照先の要素と同じ形を描く
  void _paintBody(Canvas canvas, Rect body) {
    final CustomPainter shape = switch (type) {
      GsnNodeType.awaySolution => EvidencePainter(),
      GsnNodeType.awayContext => RoundedRectPainter(Colors.purple.shade100, 12),
      GsnNodeType.awayAssumption => AnnotatedOvalPainter(Colors.yellow.shade100, 'A'),
      GsnNodeType.awayJustification => AnnotatedOvalPainter(Colors.teal.shade100, 'J'),
      _ => _AwayGoalBodyPainter(),
    };
    shape.paint(canvas, body.size);
  }

  // 帯の右端に参照先の状態を記号で描く（見つかった: 緑のチェック / 未確認: 灰色の ? / 問題あり: 赤の !）
  static void _paintStatusIcon(Canvas canvas, Rect band, AwayStatus status) {
    final c = Offset(band.right - 10, band.center.dy);
    if (status == AwayStatus.ok) {
      canvas.drawPath(
          Path()
            ..moveTo(c.dx - 5, c.dy)
            ..lineTo(c.dx - 1.5, c.dy + 4)
            ..lineTo(c.dx + 5, c.dy - 4),
          Paint()
            ..color = Colors.green.shade800
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2);
      return;
    }
    final tp = TextPainter(
      text: TextSpan(
        text: status == AwayStatus.notChecked ? '?' : '!',
        style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.bold,
            color: status == AwayStatus.notChecked
                ? Colors.black54
                : Colors.red.shade800),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, c - Offset(tp.width / 2, tp.height / 2));
  }

  @override
  bool shouldRepaint(covariant AwayElementPainter oldDelegate) =>
      oldDelegate.type != type ||
      oldDelegate.label != label ||
      oldDelegate.module != module ||
      oldDelegate.status != status ||
      oldDelegate.isPalette != isPalette;
}

// ★追加(GSN v3 1:4.2): Module Reference。左上に小さな長方形が付いた長方形（モジュールの記号）。
// 上の段にモジュール名、その下に説明を書く。評価結果では参照先の状態を右上に記号で示す。
class ModuleReferencePainter extends CustomPainter {
  final String label;
  final String module;
  final AwayStatus? status;
  final bool isPalette;
  // ★追加(GSN v3 1:4.2 / 1:4.4): 同じ箱の形で描く 4 種類。
  // Module Reference と Module（アーキテクチャ図）は左上にタブ、
  // Contract Reference と Contract（アーキテクチャ図）は左上と右下に同じ大きさの小さな四角。
  final GsnNodeType type;
  ModuleReferencePainter(
      {required this.label,
      required this.module,
      this.status,
      this.isPalette = false,
      this.type = GsnNodeType.moduleReference});

  bool get _isContract =>
      type == GsnNodeType.contractReference || type == GsnNodeType.archContract;
  bool get _isArchitecture => _architectureTypes.contains(type);

  @override
  void paint(Canvas canvas, Size size) {
    final tabH = isPalette ? 7.0 : 10.0;
    final tabW = min(size.width * 0.35, isPalette ? 26.0 : 44.0);
    final body = Rect.fromLTWH(
        0, tabH, size.width, size.height - tabH - (_isContract ? tabH : 0));
    final tab = Rect.fromLTWH(0, 0, tabW, tabH);
    final fillColor = _isArchitecture
        ? Colors.white
        : switch (status) {
            AwayStatus.ok => Colors.green.shade50,
            null || AwayStatus.notChecked => Colors.orange.shade50,
            _ => Colors.red.shade50,
          };
    final fill = Paint()..color = fillColor;
    final border = Paint()
      ..color = Colors.black
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;
    canvas.drawRect(tab, fill);
    canvas.drawRect(tab, border);
    if (_isContract) {
      final foot = Rect.fromLTWH(size.width - tabW, body.bottom, tabW, tabH);
      canvas.drawRect(foot, fill);
      canvas.drawRect(foot, border);
    }
    canvas.drawRect(body, fill);
    canvas.drawRect(body, border);
    if (isPalette) return;

    final moduleTp = TextPainter(
      text: TextSpan(
        text: module.isEmpty
            ? (_isContract ? '契約モジュール未設定' : 'モジュール未設定')
            : module,
        style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.bold,
            color: module.isEmpty ? Colors.black38 : Colors.black87),
      ),
      maxLines: 1,
      ellipsis: '…',
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: max(0.0, size.width - (status == null ? 12 : 28)));
    moduleTp.paint(canvas, Offset(6, body.top + 3));
    if (status != null) {
      AwayElementPainter._paintStatusIcon(
          canvas, Rect.fromLTWH(0, body.top, size.width, moduleTp.height + 6), status!);
    }

    if (label.isNotEmpty) {
      final top = body.top + moduleTp.height + 6;
      final area = Rect.fromLTWH(0, top, size.width, max(0.0, body.bottom - top));
      final tp = TextPainter(
        text: TextSpan(
          text: label,
          style: const TextStyle(fontSize: 12, color: Colors.black),
        ),
        textAlign: TextAlign.center,
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: max(0.0, size.width - 12));
      canvas.save();
      canvas.clipRect(area);
      tp.paint(canvas,
          Offset((size.width - tp.width) / 2, area.top + (area.height - tp.height) / 2));
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(covariant ModuleReferencePainter oldDelegate) =>
      oldDelegate.label != label ||
      oldDelegate.module != module ||
      oldDelegate.status != status ||
      oldDelegate.type != type ||
      oldDelegate.isPalette != isPalette;
}

// ★追加(GSN v3 1:3.5): Instantiation Data Reference。テンプレートの具体化データへの参照を、
// 頂点が上の三角形の中に書く。GSN の要素ではなく、テンプレートの一番上の要素へ点線でつなぐ。
class InstantiationDataPainter extends CustomPainter {
  final String label;
  final bool isPalette;
  InstantiationDataPainter({required this.label, this.isPalette = false});

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..moveTo(size.width / 2, 0)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(path, Paint()..color = Colors.grey.shade100);
    canvas.drawPath(
        path,
        Paint()
          ..color = Colors.black
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.2);
    if (isPalette) return;
    final tp = TextPainter(
      text: TextSpan(
        text: label.isEmpty ? '<具体化データ>' : label,
        style: TextStyle(
            fontSize: 11, color: label.isEmpty ? Colors.black38 : Colors.black),
      ),
      textAlign: TextAlign.center,
      maxLines: 2,
      ellipsis: '…',
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: size.width * 0.6);
    tp.paint(canvas,
        Offset((size.width - tp.width) / 2, size.height - tp.height - 4));
  }

  @override
  bool shouldRepaint(covariant InstantiationDataPainter oldDelegate) =>
      oldDelegate.label != label || oldDelegate.isPalette != isPalette;
}

class _AwayGoalBodyPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(rect, Paint()..color = Colors.lightBlue.shade100);
    canvas.drawRect(
        rect,
        Paint()
          ..color = Colors.black
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class UndevelopedPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final borderPaint = Paint()
      ..color = Colors.black
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke;

    // 菱形を描画するためのパスを作成
    final path = Path()
      // 上辺の中央からスタート
      ..moveTo(size.width / 2, 0)
      // 右辺の中央へ線を引く
      ..lineTo(size.width, size.height / 2)
      //  下辺の中央へ線を引く
      ..lineTo(size.width / 2, size.height)
      // 左辺の中央へ線を引く
      ..lineTo(0, size.height / 2)
      // パスを閉じて始点へ戻る
      ..close();

    // 作成したパスを描画
    canvas.drawPath(path, borderPaint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class RecordPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    //  白い塗りつぶしの設定
    final fillPaint = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.fill;

    // 黒い枠線の設定
    final borderPaint = Paint()
      ..color = Colors.black
      ..strokeWidth = 1
      ..style = PaintingStyle.stroke;

    //描画領域いっぱいの四角形を定義
    final rect = Rect.fromLTWH(0, 0, size.width, size.height);

    //白い円（楕円）を塗りつぶして描画
    canvas.drawOval(rect, fillPaint);
    //その上に黒い枠線を描画
    canvas.drawOval(rect, borderPaint);
  }
   @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}


class LambdaPainter extends CustomPainter {
  final String label;
  LambdaPainter({required this.label});

  @override
  void paint(Canvas canvas, Size size) {
    // 塗りつぶしは白、枠線は黒
    final paint = Paint()..color = Colors.white;
    final borderPaint = Paint()
      ..color = Colors.black
      ..strokeWidth = 1
      ..style = PaintingStyle.stroke;
    final linePaint = Paint() // コネクタ用の太い線
      ..color = Colors.black
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke;

    // --- 1. 定数定義と座標計算 ---
    const double wRatioTee = 0.25;
    const double wRatioTriangle = 0.10;
    const double triangleHeightRatio = 0.5; // 三角形の高さをノード全体の高さの50%に制限
    final double tBarLength = size.height * 0.5;

    final double wTee = size.width * wRatioTee;
    final double wTriangle = size.width * wRatioTriangle;
    final double wOval = size.width - wTee - wTriangle;

    // 形状の開始・終了X座標
    final double xTeeEnd = wTee;        // Tと三角形の境界
    final double xTriangleEnd = wTee + wTriangle; // 三角形と楕円の境界
    final double centerY = size.height / 2;

    // 三角形の高さ関連
    final double triangleBaseYTop    = centerY - (size.height * triangleHeightRatio) / 2;
    final double triangleBaseYBottom = centerY + (size.height * triangleHeightRatio) / 2;

    // Tの垂直線はTコネクタ領域の中央に配置
    final double tBarX = wTee / 2;

    // --- 2. T-Connectorの描画 ---
    // (A) クロスバー（垂直線）
    canvas.drawLine(
      Offset(tBarX, centerY - tBarLength),
      Offset(tBarX, centerY + tBarLength),
      linePaint,
    );
    // (B) ステム（水平線）: 垂直線から三角形の基部まで
    canvas.drawLine(
      Offset(tBarX, centerY),
      Offset(xTeeEnd, centerY),
      linePaint,
    );

    // --- 3. Triangleの描画 (中央部) ---
    final trianglePath = Path()
      ..moveTo(xTeeEnd, triangleBaseYTop)
      ..lineTo(xTriangleEnd, centerY)
      ..lineTo(xTeeEnd, triangleBaseYBottom)
      ..close();
    canvas.drawPath(trianglePath, paint);
    canvas.drawPath(trianglePath, borderPaint);

    // --- 4. Ovalの描画 (右側) ---
    final ovalRect = Rect.fromLTWH(xTriangleEnd, 0, wOval, size.height);
    canvas.drawOval(ovalRect, paint);
    canvas.drawOval(ovalRect, borderPaint);

    // --- 5. 楕円内にラベルテキストを描画 ---
    if (label.isNotEmpty) {
      const double padding = 8.0;
      final textPainter = TextPainter(
        text: TextSpan(
          text: label,
          style: const TextStyle(
            color: Colors.black,
            fontSize: 12,
            fontWeight: FontWeight.bold,
          ),
        ),
        textDirection: TextDirection.ltr,
        textAlign: TextAlign.center,
        maxLines: 3,
        ellipsis: '...',
      );
      // 楕円の幅からパディングを引いた範囲でレイアウト
      textPainter.layout(maxWidth: wOval - padding * 2);
      // 楕円の中央に配置
      final textX = xTriangleEnd + (wOval - textPainter.width) / 2;
      final textY = (size.height - textPainter.height) / 2;
      textPainter.paint(canvas, Offset(textX, textY));
    }
  }

  @override
  bool shouldRepaint(covariant LambdaPainter oldDelegate) =>
      oldDelegate.label != label;
}


class ApplicationPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final borderPaint = Paint()
      ..color = Colors.black
      ..strokeWidth = 2.0 // 線を太くする
      ..style = PaintingStyle.stroke;

    final fillPaint = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.fill;

    // --- 1. 定数定義 ---
    // ノードの約 40% を Hub コネクタ部分に割り当てる
    final double hubWidth = size.width * 0.4;
    final double centerH = size.height * 0.5;

    // --- 2. Hubのコネクタ部分 (線のみ描画) ---
    final double hubCenter = hubWidth * 0.5;

    // 縦線
    canvas.drawLine(Offset(hubCenter, 0), Offset(hubCenter, size.height), borderPaint);

    // 横線（中央の縦線から右側の三角形の境界まで）
    canvas.drawLine(Offset(hubCenter, centerH), Offset(hubWidth, centerH), borderPaint);

    // --- 3. Applicationの三角形部分 (右側 60%) ---
    final double triangleStart = hubWidth;

    final Path trianglePath = Path()
      ..moveTo(triangleStart, centerH)               // Hubコネクタの終点から開始
      ..lineTo(size.width, 0)                        // 右上の頂点
      ..lineTo(size.width, size.height)              // 右下の頂点
      ..close();

    // 三角形の塗りつぶしと枠線
    canvas.drawPath(trianglePath, fillPaint);
    canvas.drawPath(trianglePath, borderPaint);

    // 境界線が三角形に上書きされる可能性があるので、Hub線を再度描画
    canvas.drawLine(Offset(hubCenter, 0), Offset(hubCenter, size.height), borderPaint);
    canvas.drawLine(Offset(hubCenter, centerH), Offset(hubWidth, centerH), borderPaint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class MapPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = Colors.black;
    final linePaint = Paint()..color = Colors.black..strokeWidth = 2;

    final rectSize = size.width * 0.4;
    final rect = Rect.fromCenter(
      center: Offset(size.width * 0.5, size.height * 0.5),
      width: rectSize,
      height: rectSize,
    );
    canvas.drawRect(rect, paint);

  //  canvas.drawLine(Offset(size.width * 0.5, 0), Offset(size.width*0.5, rect.top), linePaint);
  //  canvas.drawLine(Offset(size.width * 0.5, rect.bottom), Offset(size.width*0.5, size.height), linePaint);
    canvas.drawLine(Offset(rect.right, size.height * 0.5), Offset(size.width, size.height * 0.5), linePaint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}


class RecordLabelPainter extends CustomPainter {
  final String label;

  RecordLabelPainter({required this.label});

  @override
  void paint(Canvas canvas, Size size) {
    //左側に縦線を描画する
    final linePaint = Paint()
      ..color = Colors.black
      ..strokeWidth = 2;
    final lineX = size.width / 2; // 線のX座標
    canvas.drawLine(Offset(lineX, 0), Offset(lineX, size.height), linePaint);

    //表示する文字のスタイルを準備する
    final textSpan = TextSpan(
      text: label,
      style: const TextStyle(
        color: Colors.black,
        fontSize: 12,
        fontWeight: FontWeight.bold,
      ),
    );

    //文字を描画するためのTextPainterを準備する
    final textPainter = TextPainter(
      text: textSpan,
      textDirection: TextDirection.ltr,
      maxLines: 5, // 複数行を許容
      ellipsis: '...', // はみ出した場合は...で省略
    );

    //文字をレイアウトする (どこにどのサイズで描画するか計算)
    final textStartX = lineX + 10.0; // 線の右側10pxの位置から文字を開始
    final availableWidth = size.width - textStartX; // 文字が使える横幅
    textPainter.layout(
        minWidth: 0, maxWidth: availableWidth > 0 ? availableWidth : 0);

    // 計算された位置に文字を実際に描画する
    // Y座標を計算して、上下中央に配置する
    final offsetY = (size.height - textPainter.height) / 2;
    textPainter.paint(canvas, Offset(textStartX, offsetY));
  }

  @override
  bool shouldRepaint(covariant RecordLabelPainter oldDelegate) {
    // ラベルが変更された場合のみ再描画する
    return oldDelegate.label != label;
  }
}


class RecordAccessPainter extends CustomPainter {
  final String label;

  RecordAccessPainter({required this.label});

  @override
  void paint(Canvas canvas, Size size) {
    // 右端に縦線を描画する
    final linePaint = Paint()
      ..color = Colors.black
      ..strokeWidth = 2;
    // ノードの右端から5px内側に線を引く
    final lineX = size.width / 2;
    canvas.drawLine(Offset(lineX, 0), Offset(lineX, size.height), linePaint);

    //表示する文字を準備する (TextPainter)
    final textSpan = TextSpan(
      text: label,
      style: const TextStyle(
        color: Colors.black,
        fontSize: 12,
        fontWeight: FontWeight.bold,
      ),
    );
    final textPainter = TextPainter(
      text: textSpan,
      textDirection: TextDirection.ltr,
      maxLines: 5,
      ellipsis: '...', // はみ出した場合は...
    );

    //文字が使用できる横幅を計算してレイアウトする
    const textPaddingRight = 8.0; // 文字と線の間の余白
    final availableWidth = lineX - textPaddingRight;
    textPainter.layout(
        minWidth: 0, maxWidth: availableWidth > 0 ? availableWidth : 0);

    // 計算された位置に文字を描画する
    // Y座標を計算して、上下中央に配置
    final textOffsetY = (size.height - textPainter.height) / 2;
    // X座標は0から開始（左端から描画）
    textPainter.paint(canvas, Offset(0, textOffsetY));
  }

  @override
  bool shouldRepaint(covariant RecordAccessPainter oldDelegate) {
    // ラベルが変更された場合のみ再描画
    return oldDelegate.label != label;
  }
}

class XPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    // 1. 白い塗りつぶしの設定
    final fillPaint = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.fill;

    // 2. 黒い枠線の設定
    final borderPaint = Paint()
      ..color = Colors.black
      ..strokeWidth = 1
      ..style = PaintingStyle.stroke;

    // 3. 六角形の形（パス）を作る
    final path = Path();
    // 左右の尖り具合（幅の15%くらいを尖らせる）
    final double offset = size.width * 0.15;

    path.moveTo(offset, 0);                        // 左上
    path.lineTo(size.width - offset, 0);           // 右上
    path.lineTo(size.width, size.height / 2);      // 右端（尖っている部分）
    path.lineTo(size.width - offset, size.height); // 右下
    path.lineTo(offset, size.height);              // 左下
    path.lineTo(0, size.height / 2);               // 左端（尖っている部分）
    path.close();                                  // パスを閉じる

    // 4. 描画実行
    canvas.drawPath(path, fillPaint);   // 白で塗る
    canvas.drawPath(path, borderPaint); // 黒で枠線を書く
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
extension on Offset {
  Offset normalize() {
    final d = distance;
    return d == 0 ? this : this / d;

  }
}

// 評価結果を読み取り専用で表示するダイアログ。エディタの _nodes/_edges は変更しない。
class GsnResultViewer extends StatefulWidget {
  final List<GsnNode> nodes;
  final List<GsnEdge> edges;
  // 別の図を参照する要素があるときだけ、[nodes] が参照先を差し込んだ結果かどうかを渡す。
  // null なら切り替えを出さない。
  final bool? inlined;
  // もう一方のやり方で評価し直す（失敗したときは null）。[inlined] と一緒に渡す。
  final Future<ModuleGraph?> Function(bool inline)? onEvaluate;

  const GsnResultViewer({
    super.key,
    required this.nodes,
    required this.edges,
    this.inlined,
    this.onEvaluate,
  });

  @override
  State<GsnResultViewer> createState() => _GsnResultViewerState();
}

class _GsnResultViewerState extends State<GsnResultViewer> {
  // 一度評価した結果は取っておき、切り替えるときは評価し直さない
  final Map<bool, ModuleGraph> _results = {};
  late bool _inline = widget.inlined ?? false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _results[_inline] = ModuleGraph(widget.nodes, widget.edges);
  }

  Future<void> _switchTo(bool inline) async {
    if (inline == _inline || _busy) return;
    if (!_results.containsKey(inline)) {
      final evaluate = widget.onEvaluate;
      if (evaluate == null) return;
      setState(() => _busy = true);
      final result = await evaluate(inline);
      if (!mounted) return;
      setState(() => _busy = false);
      if (result == null) return; // エラーは評価した側が表示している
      _results[inline] = result;
    }
    setState(() => _inline = inline);
  }

  @override
  Widget build(BuildContext context) {
    final nodes = _results[_inline]!.nodes;
    final edges = _results[_inline]!.edges;
    // キャンバスのサイズ計算
    double maxX = 0;
    double maxY = 0;
    for (var n in nodes) {
      if (n.position.dx > maxX) maxX = n.position.dx;
      if (n.position.dy > maxY) maxY = n.position.dy;
    }
    // ノードの幅なども考慮して少し余裕を持たせる
    final canvasWidth = max(800.0, maxX + 200);
    final canvasHeight = max(600.0, maxY + 200);

    return Dialog(
      insetPadding: const EdgeInsets.all(20),
      child: Column(
        children: [
          AppBar(
            title: const Text("評価結果ビューア"),
            automaticallyImplyLeading: false,
            actions: [
              if (widget.inlined != null) ...[
                if (_busy)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 8),
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(value: false, label: Text('確かめるだけ')),
                    ButtonSegment(value: true, label: Text('差し込んで評価')),
                  ],
                  selected: {_inline},
                  showSelectedIcon: false,
                  onSelectionChanged: _busy ? null : (s) => _switchTo(s.first),
                ),
                const SizedBox(width: 8),
              ],
              // 評価後の図もPDFに保存できるようにする（画面と同じPainterで出力する）
              IconButton(
                icon: const Icon(Icons.picture_as_pdf),
                tooltip: 'PDF保存（評価結果）',
                onPressed: nodes.isEmpty
                    ? null
                    : () async {
                        try {
                          await _exportDiagramPdf(
                            nodes: nodes,
                            edges: edges,
                            edgePainter: _ResultBackgroundPainter(nodes, edges),
                            fileName: 'gsn_evaluated.pdf',
                          );
                        } catch (e) {
                          if (context.mounted) _showPdfErrorDialog(context, e);
                        }
                      },
              ),
              IconButton(
                icon: const Icon(Icons.close),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
          Expanded(
            child: InteractiveViewer(
              boundaryMargin: const EdgeInsets.all(double.infinity),
              minScale: 0.1,
              maxScale: 5.0,
              constrained: false,
              child: SizedBox(
                width: canvasWidth,
                height: canvasHeight,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    // 差し込んだ部分の境目の枠と、エッジの描画
                    CustomPaint(
                      size: Size(canvasWidth, canvasHeight),
                      painter: _ResultBackgroundPainter(nodes, edges),
                    ),
                    // ノードの描画
                    ...nodes.map((node) {
                      return Positioned(
                        left: node.position.dx,
                        top: node.position.dy,
                        // ★修正点: エディタ本体と同じ描画関数を再利用する
                        // これにより、Strategyは平行四辺形、Evidenceは楕円など、
                        // エディタと全く同じ見た目で表示されます。
                        child: _buildGsnShapeWidget(
                          node,
                          // ★追加(Dialectic): DefeaterがdefeatedかinDoubtかを表示に反映する
                          defeaterBacked: node.type == GsnNodeType.defeater
                              ? _isDefeaterBacked(node, nodes, edges)
                              : false,
                        ),
                      );
                    }).toList(),
                    // ★追加(PGSN v0.0.4): 未展開・未具体化の印をノードの下辺に重ねる
                    IgnorePointer(
                      child: CustomPaint(
                        size: Size(canvasWidth, canvasHeight),
                        painter: _NodeMarkerPainter(nodes),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}



  // ▼▼▼ 色の定義を編集画面（各Painter）に合わせる ▼▼▼
  Color _getNodeColor(GsnNodeType type) {
    switch (type) {
      case GsnNodeType.goal:
        return Colors.lightBlue.shade100; // 編集画面のGoal色
      case GsnNodeType.strategy:
        return Colors.orangeAccent.shade100; // 編集画面のStrategy色
      case GsnNodeType.context:
        return Colors.purple.shade100; // 編集画面のContext色
      case GsnNodeType.assumption:
        return Colors.yellow.shade100; // 編集画面のAssumption色
      case GsnNodeType.justification:
        return Colors.teal.shade100; // 編集画面のJustification色
      case GsnNodeType.defeater: // ★追加(Defeater)
        return Colors.red.shade100; // 編集画面のDefeater色
      case GsnNodeType.map:
        return Colors.black; // 編集画面のMap色
      case GsnNodeType.evidence:
      case GsnNodeType.undeveloped:
      case GsnNodeType.record:
      case GsnNodeType.lambda:
      case GsnNodeType.application:
      default:
        return Colors.white; // その他は基本白
    }
  }

  // ▼▼▼ ノードの形状定義（Evidenceを楕円にする） ▼▼▼
  // ★注記(Defeater): このビューアはShapeBorder（楕円/角丸四角形）のみ対応のため、
  // 編集画面のような六角形は再現できない。Defeaterは角丸四角形（既定のradius=8.0）にフォールバックする。
  ShapeBorder _getNodeShape(GsnNodeType type) {
    if (type == GsnNodeType.evidence ||
        type == GsnNodeType.assumption ||
        type == GsnNodeType.justification) {
      // Evidence/Assumption/Justificationは楕円形
      return const OvalBorder(side: BorderSide(color: Colors.black));
    }
    // その他は角丸四角形または四角形
    // GoalとMapは角を丸めない、Context等は丸める
    double radius = 8.0;
    if (type == GsnNodeType.goal || type == GsnNodeType.map) {
      radius = 0.0;
    } else if (type == GsnNodeType.context) {
      radius = 12.0;
    }

    return RoundedRectangleBorder(
      side: const BorderSide(color: Colors.black),
      borderRadius: BorderRadius.circular(radius),
    );
  }
