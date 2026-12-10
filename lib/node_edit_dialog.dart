// ノードの編集ダイアログ。普通の要素と、別の図を参照する Away 要素を 1 つのダイアログで扱う。
// main.dart は dart:html と Firebase に依存するので、ダイアログだけをここに分けて
// 単体でテストできるようにしている（test/node_edit_dialog_test.dart）。
import 'package:flutter/material.dart';

import 'edge_edit_dialog.dart' show EdgeMultiplicity;

/// ダイアログで「保存」を押したときの内容。
class NodeEditResult {
  final String label;
  final bool isAway;
  final String module;
  final bool isPublic;
  final bool isUndeveloped;

  /// GSN v3 の Choice（子へ向かう線を菱形でまとめる）。null なら付けない。文字列は注記。
  final String? choice;

  /// Choice の菱形の手前（幹）に付ける印と個数（GSN v3 2:8.1.6）
  final EdgeMultiplicity choiceMultiplicity;
  final String choiceCardinality;

  /// 要素に付ける ACP の識別子（GSN v3 1:5.2.2）。空なら付けない。
  final String acp;

  /// 「契約で支える予定」の印（GSN v3 1:4.2）。未展開とは両立しない。
  final bool contractPending;

  const NodeEditResult({
    required this.label,
    required this.isAway,
    required this.module,
    required this.isPublic,
    required this.isUndeveloped,
    this.choice,
    this.choiceMultiplicity = EdgeMultiplicity.none,
    this.choiceCardinality = '',
    this.acp = '',
    this.contractPending = false,
  });
}

class NodeEditDialog extends StatefulWidget {
  /// 要素の種類の表示名（Goal、Evidence など）。Away かどうかには関係しない。
  final String typeName;
  final String initialLabel;
  final String initialModule;
  final bool initialIsAway;
  final bool initialIsPublic;
  final bool initialIsUndeveloped;
  final String? initialChoice;
  final EdgeMultiplicity initialChoiceMultiplicity;
  final String initialChoiceCardinality;
  final String initialAcp;
  final bool initialContractPending;

  /// 「別の図を参照する」を出すか。参照先になれる種類の要素だけ true。
  final bool canReference;

  /// Module Reference（参照先のモジュールの論証全体を指す要素）。常に参照先を入れる欄を出し、
  /// 切り替えや公開・未展開の欄は出さない。
  final bool isModuleReference;
  final bool canBePublic;
  final bool canBeUndeveloped;

  /// 「選択（Choice）」を出すか。下の子へ線を伸ばす Goal / Strategy だけ true。
  final bool canChoose;

  /// ACP を付けられるか（成果物を参照する Evidence / Context など）
  final bool canHaveAcp;

  /// 「契約で支える予定」を付けられるか（Goal だけ。契約モジュールでは付けられない）
  final bool canBeContractPending;

  /// モジュール名の欄の見出し（アーキテクチャ図の Module では「モジュール名」）
  final String moduleFieldLabel;

  /// 普通の要素から Away にできない理由。null なら切り替えられる。
  final String? referenceBlockedReason;
  final String? undevelopedHint;

  /// 名前の欄の下に出す説明（Lambda の変数名の書き方など）。null なら出さない。
  final String? labelHint;

  /// 名前の欄を複数行にするか（値リストは値を 1 行に 1 つずつ書く）
  final bool multilineLabel;

  /// アカウントに保存した図から参照先を選ぶ。
  final Future<String?> Function()? pickModule;

  /// 参照先の図の公開要素から説明文を選ぶ。引数は参照先のモジュール名。
  final Future<String?> Function(String module)? pickClaim;

  const NodeEditDialog({
    super.key,
    required this.typeName,
    required this.initialLabel,
    this.initialModule = '',
    this.initialIsAway = false,
    this.initialIsPublic = false,
    this.initialIsUndeveloped = false,
    this.initialChoice,
    this.initialChoiceMultiplicity = EdgeMultiplicity.none,
    this.initialChoiceCardinality = '',
    this.initialAcp = '',
    this.initialContractPending = false,
    this.canReference = false,
    this.isModuleReference = false,
    this.canBePublic = false,
    this.canBeUndeveloped = false,
    this.canChoose = false,
    this.canHaveAcp = false,
    this.canBeContractPending = false,
    this.referenceBlockedReason,
    this.moduleFieldLabel = '参照先のモジュール名',
    this.undevelopedHint,
    this.labelHint,
    this.multilineLabel = false,
    this.pickModule,
    this.pickClaim,
  });

  @override
  State<NodeEditDialog> createState() => _NodeEditDialogState();
}

class _NodeEditDialogState extends State<NodeEditDialog> {
  late final TextEditingController _labelCtl =
      TextEditingController(text: widget.initialLabel);
  late final TextEditingController _moduleCtl =
      TextEditingController(text: widget.initialModule);
  late bool _isAway = widget.initialIsAway || widget.isModuleReference;
  late bool _isPublic = widget.initialIsPublic;
  late bool _isUndeveloped = widget.initialIsUndeveloped;
  late bool _hasChoice = widget.initialChoice != null;
  late final TextEditingController _choiceCtl =
      TextEditingController(text: widget.initialChoice ?? '');
  late EdgeMultiplicity _choiceMultiplicity = widget.initialChoiceMultiplicity;
  late final TextEditingController _choiceCardinalityCtl =
      TextEditingController(text: widget.initialChoiceCardinality);
  late final TextEditingController _acpCtl =
      TextEditingController(text: widget.initialAcp);
  late bool _contractPending = widget.initialContractPending;

  @override
  void dispose() {
    _labelCtl.dispose();
    _moduleCtl.dispose();
    _choiceCtl.dispose();
    _choiceCardinalityCtl.dispose();
    _acpCtl.dispose();
    super.dispose();
  }

  void _submit() {
    if (_labelCtl.text.isEmpty && !widget.isModuleReference) {
      Navigator.pop(context);
      return;
    }
    Navigator.pop(
      context,
      NodeEditResult(
        label: _labelCtl.text,
        isAway: _isAway,
        module: _isAway ? _moduleCtl.text.trim() : '',
        isPublic: !_isAway && widget.canBePublic && _isPublic,
        isUndeveloped: !_isAway && widget.canBeUndeveloped && _isUndeveloped,
        choice: _choiceOn ? _choiceCtl.text.trim() : null,
        choiceMultiplicity:
            _choiceOn ? _choiceMultiplicity : EdgeMultiplicity.none,
        choiceCardinality:
            _choiceOn && _choiceMultiplicity == EdgeMultiplicity.many
                ? _choiceCardinalityCtl.text.trim()
                : '',
        acp: widget.canHaveAcp ? _acpCtl.text.trim() : '',
        contractPending:
            !_isAway && widget.canBeContractPending && _contractPending,
      ),
    );
  }

  bool get _choiceOn => !_isAway && widget.canChoose && _hasChoice;

  Future<void> _pickClaim() async {
    final claim = await widget.pickClaim?.call(_moduleCtl.text.trim());
    if (claim != null) _labelCtl.text = claim;
  }

  Future<void> _pickModule() async {
    final name = await widget.pickModule?.call();
    if (name != null) _moduleCtl.text = name;
  }

  String get _labelText => widget.isModuleReference
      ? '説明（任意）'
      : widget.typeName == 'Goal'
      ? '主張（参照先のゴールと同じ文面）'
      : '説明（参照先の ${widget.typeName} と同じ文面）';

  @override
  Widget build(BuildContext context) {
    // 普通の要素から Away への切り替えだけを止める。すでに Away なら外せる。
    final blockedReason = _isAway ? null : widget.referenceBlockedReason;
    final chips = <Widget>[
      if (widget.canReference && !widget.isModuleReference)
        FilterChip(
          label: const Text('別の図を参照'),
          tooltip: 'この要素の内容は別の図にある（Away ${widget.typeName}）',
          selected: _isAway,
          onSelected: blockedReason != null
              ? null
              : (v) => setState(() => _isAway = v),
        ),
      if (!_isAway && widget.canBePublic)
        FilterChip(
          label: const Text('公開'),
          tooltip: '他の図の Away 要素から参照できるようにする',
          selected: _isPublic,
          onSelected: (v) => setState(() => _isPublic = v),
        ),
      if (!_isAway && widget.canBeUndeveloped)
        FilterChip(
          label: const Text('未展開'),
          tooltip: widget.undevelopedHint ?? 'この先の論証はまだ書いていない',
          selected: _isUndeveloped,
          onSelected: (v) => setState(() {
            _isUndeveloped = v;
            // 「契約で支える予定」とは両立しない（GSN v3 1:4.2）
            if (v) _contractPending = false;
          }),
        ),
      if (!_isAway && widget.canBeContractPending)
        FilterChip(
          label: const Text('契約で支える予定'),
          tooltip: 'この主張は、まだ決めていない契約を通して別のモジュールの論証で支える',
          selected: _contractPending,
          onSelected: (v) => setState(() {
            _contractPending = v;
            if (v) _isUndeveloped = false;
          }),
        ),
      if (!_isAway && widget.canChoose)
        FilterChip(
          label: const Text('選択（Choice）'),
          tooltip: '下の子のうちどれか（m 個）で支える。子へ向かう線を黒い菱形でまとめる',
          selected: _hasChoice,
          onSelected: (v) => setState(() => _hasChoice = v),
        ),
    ];
    return AlertDialog(
      // 窓が低いときは中身をスクロールさせる（下にはみ出すのを防ぐ）
      scrollable: true,
      title: Text(widget.isModuleReference
          ? '${widget.typeName} の編集'
          : _isAway
              ? 'Away ${widget.typeName} の編集'
              : 'ノード名編集'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _labelCtl,
            autofocus: true,
            minLines: widget.multilineLabel ? 3 : null,
            maxLines: widget.multilineLabel ? 8 : 1,
            keyboardType: widget.multilineLabel ? TextInputType.multiline : null,
            decoration: _isAway
                ? InputDecoration(
                    labelText: _labelText,
                    // Module Reference は特定の要素を指さないので、公開要素から選ぶボタンは出さない
                    suffixIcon: widget.isModuleReference ? null : IconButton(
                      icon: const Icon(Icons.list),
                      tooltip: '参照先の公開 ${widget.typeName} から選ぶ',
                      onPressed: _pickClaim,
                    ),
                  )
                : InputDecoration(helperText: widget.labelHint, helperMaxLines: 3),
            onSubmitted: (_) => _submit(),
          ),
          if (chips.isNotEmpty) ...[
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerLeft,
              child: Wrap(spacing: 8, runSpacing: 4, children: chips),
            ),
          ],
          if (blockedReason != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  blockedReason,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ),
          if (_choiceOn) ...[
            TextField(
              controller: _choiceCtl,
              decoration: const InputDecoration(
                labelText: '選択の注記（任意）',
                hintText: '例: 1 of 3、m of n',
              ),
              onSubmitted: (_) => _submit(),
            ),
            Row(
              children: [
                const Expanded(child: Text('菱形の手前の印')),
                DropdownButton<EdgeMultiplicity>(
                  value: _choiceMultiplicity,
                  items: const [
                    DropdownMenuItem(
                        value: EdgeMultiplicity.none, child: Text('なし')),
                    DropdownMenuItem(
                        value: EdgeMultiplicity.many, child: Text('複数（●）')),
                    DropdownMenuItem(
                        value: EdgeMultiplicity.optional, child: Text('任意（○）')),
                  ],
                  onChanged: (v) => setState(() => _choiceMultiplicity = v!),
                ),
              ],
            ),
            if (_choiceMultiplicity == EdgeMultiplicity.many)
              TextField(
                controller: _choiceCardinalityCtl,
                decoration: const InputDecoration(
                  labelText: '選択全体の個数（任意）',
                  hintText: '例: n、0..x',
                ),
                onSubmitted: (_) => _submit(),
              ),
          ],
          if (widget.canHaveAcp)
            TextField(
              controller: _acpCtl,
              decoration: const InputDecoration(
                labelText: 'ACP（任意）',
                hintText: '例: ACP1、ACP1[Confidence]',
                helperText: '参照する成果物への確信を別の論証で示すときの識別子（■）',
              ),
              onSubmitted: (_) => _submit(),
            ),
          if (_isAway)
            TextField(
              controller: _moduleCtl,
              decoration: InputDecoration(
                labelText: widget.moduleFieldLabel,
                suffixIcon: IconButton(
                  icon: const Icon(Icons.folder_special),
                  tooltip: 'アカウントに保存した図から選ぶ',
                  onPressed: _pickModule,
                ),
              ),
              onSubmitted: (_) => _submit(),
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('キャンセル'),
        ),
        TextButton(onPressed: _submit, child: const Text('保存')),
      ],
    );
  }
}
