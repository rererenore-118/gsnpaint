// アンケートの中身（lib/survey.dart）のテスト。
//   flutter test test/survey_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:gsnpaint/survey.dart';

Map<String, Object> answers(List<int> umux) => {
  'gsn_exp': 'seen',
  'prog_exp': '1to3',
  for (var i = 0; i < umux.length; i++) umuxKey(i): umux[i],
  'good': '',
  'bad': '',
};

void main() {
  test('UMUX-Lite 得点: 2 問の（答え−1）の合計 ÷ 12 × 100', () {
    expect(umuxLiteScore(answers([7, 7])), 100);
    expect(umuxLiteScore(answers([1, 1])), 0);
    expect(umuxLiteScore(answers([4, 4])), 50);
    expect(umuxLiteScore(answers([6, 5])), closeTo(75, 1e-9));
    expect(umuxLiteScore(answers([3])), isNull);
    expect(umuxLiteScore(answers([8, 4])), isNull);
  });

  test('SUS 換算: 0.65 × UMUX-Lite + 22.9', () {
    expect(umuxLiteSusEquivalent(answers([7, 7])), closeTo(87.9, 1e-9));
    expect(umuxLiteSusEquivalent(answers([4, 4])), closeTo(55.4, 1e-9));
    expect(umuxLiteSusEquivalent(answers([3])), isNull);
  });

  test('未回答の数は経験の 2 問と UMUX-Lite の 2 問だけ数える（自由記述は任意）', () {
    expect(SurveyResponse.missingCount({}), 4);
    expect(SurveyResponse.missingCount(answers([4, 4])), 0);
    expect(SurveyResponse.missingCount(answers([4])), 1);
  });

  test('CSV: BOM 付き、見出しの後に 1 行 1 回答、カンマや改行は引用符で囲む', () {
    final csv = surveyResponsesToCsv([
      StoredSurveyResponse(
        respondent: 'uid1',
        participantId: '',
        submittedAt: DateTime(2026, 11, 19, 9, 5),
        updatedAt: DateTime(2026, 11, 20, 10, 0),
        answers: {
          ...answers([4, 4]),
          'good': '見やすい, 速い',
          'bad': '1行目\n"2行目"',
        },
      ),
    ]);
    final lines = csv.substring(1).split('\r\n');
    expect(csv.startsWith('﻿'), isTrue);
    expect(
      lines[0],
      '参加者番号,回答者,回答日時,更新日時,gsn_exp,prog_exp,umux1,umux2,'
      'umux_lite,sus_equivalent,good,bad',
    );
    expect(
      lines[1],
      'P001,uid1,2026-11-19 09:05,2026-11-20 10:00,seen,1to3,4,4,50.0,55.4,'
      '"見やすい, 速い","1行目\n""2行目"""',
    );
  });

  test('参加者番号は回答者に聞かず、最初の回答日時の順に P001 から振る', () {
    StoredSurveyResponse r(String uid, int day, [int? updated]) => StoredSurveyResponse(
      respondent: uid,
      participantId: '',
      submittedAt: DateTime(2026, 12, day),
      updatedAt: updated == null ? null : DateTime(2026, 12, updated),
      answers: answers([4, 4]),
    );
    final lines = surveyResponsesToCsv([r('c', 3), r('a', 1, 9), r('b', 2)])
        .substring(1)
        .split('\r\n');
    expect(lines.sublist(1, 4).map((l) => l.split(',').take(2).join(',')),
        ['P001,a', 'P002,b', 'P003,c']);
  });
}
