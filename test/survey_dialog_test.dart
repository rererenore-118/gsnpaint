// アンケートのダイアログ（lib/survey_dialog.dart）のテスト。
//   flutter test test/survey_dialog_test.dart
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gsnpaint/survey.dart';
import 'package:gsnpaint/survey_dialog.dart';

Future<List<SurveyResponse?>> openDialog(
  WidgetTester tester, [
  Map<String, Object?>? initial,
]) async {
  tester.view.physicalSize = const Size(1000, 2000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final results = <SurveyResponse?>[];
  await tester.pumpWidget(MaterialApp(
    home: Builder(
      builder: (context) => TextButton(
        onPressed: () async => results.add(await showDialog<SurveyResponse>(
          context: context,
          builder: (_) => SurveyDialog(initial: initial),
        )),
        child: const Text('open'),
      ),
    ),
  ));
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return results;
}

Future<void> tapLikert(WidgetTester tester, int i, int value) async {
  final row = find.byKey(ValueKey(umuxKey(i)));
  await tester.ensureVisible(row);
  await tester.tap(find.descendant(of: row, matching: find.text('$value')));
  await tester.pump();
}

void main() {
  testWidgets('全部答えると送信でき、確認のあとに回答が返る', (tester) async {
    final results = await openDialog(tester);

    FilledButton submit() => tester.widget(find.widgetWithText(FilledButton, '送信'));
    expect(submit().onPressed, isNull);
    expect(find.text('未回答 4 問'), findsOneWidget);

    expect(find.textContaining('参加者番号'), findsNothing);
    await tester.tap(find.text('自分で書いたことがある'));
    await tester.tap(find.text('3 年以上'));
    await tapLikert(tester, 0, 6);
    await tapLikert(tester, 1, 5);
    await tester.enterText(find.widgetWithText(TextField, '使ってみて良かった点'), '線が見やすい');
    await tester.pumpAndSettle();
    expect(submit().onPressed, isNotNull);

    await tester.tap(find.widgetWithText(FilledButton, '送信'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '送信'));
    await tester.pumpAndSettle();

    final r = results.single!;
    expect(r.participantId, '');
    expect(r.answers['gsn_exp'], 'wrote');
    expect(r.answers['prog_exp'], 'gt3');
    expect(r.answers['umux1'], 6);
    expect(r.answers['umux2'], 5);
    expect(r.answers['good'], '線が見やすい');
    expect(r.answers['bad'], '');
    expect(umuxLiteScore(r.answers), closeTo(75, 1e-9));
  });

  testWidgets('前の回答を渡すと入った状態で開き、直して更新できる', (tester) async {
    final results = await openDialog(tester, {
      'gsn_exp': 'seen',
      'prog_exp': 'lt1',
      'umux1': 3,
      'umux2': 4,
      'good': '前の感想',
      'bad': '',
    });
    expect(find.text('アンケート（回答を直す）'), findsOneWidget);
    expect(find.textContaining('未回答'), findsNothing);
    expect(find.text('前の感想'), findsOneWidget);

    await tapLikert(tester, 0, 7);
    await tester.tap(find.text('3 年以上'));
    await tester.enterText(find.widgetWithText(TextField, '使いにくかった点・改善してほしい点'), '文字が小さい');
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(FilledButton, '更新'));
    await tester.pumpAndSettle();
    expect(find.text('回答の更新'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '更新'));
    await tester.pumpAndSettle();

    final r = results.single!;
    expect(r.answers, {
      'gsn_exp': 'seen',
      'prog_exp': 'gt3',
      'umux1': 7,
      'umux2': 4,
      'good': '前の感想',
      'bad': '文字が小さい',
    });
  });
}
