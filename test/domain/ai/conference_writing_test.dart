import 'dart:async';
import 'dart:convert';

import 'package:attenlume/domain/ai/conference_writing.dart';
import 'package:attenlume/domain/ai/session_summary.dart';
import 'package:attenlume/domain/ai/text_generation_engine.dart';
import 'package:attenlume/domain/services/conference_writer.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../fixtures/fake_text_generation_engine.dart';

SessionSummary summaryOf(
  String id, {
  String text = 'The talk argued for smaller data teams.',
  int points = 3,
  int followUps = 1,
  DateTime? at,
  bool? hasPrivateNotes = false,
  String? fingerprint,
}) => SessionSummary(
  activityId: id,
  modelId: 'gemma',
  createdAt: at ?? DateTime.utc(2026, 12, 1),
  materialFingerprint: fingerprint ?? 'fp-$id',
  summary: text,
  points: [
    for (var i = 0; i < points; i++)
      SummaryItem(
        text: 'Point $i of $id',
        at: Duration(seconds: i),
      ),
  ],
  followUps: [
    for (var i = 0; i < followUps; i++)
      SummaryItem(
        text: 'Follow-up $i of $id',
        at: Duration(seconds: i),
      ),
  ],
  questions: const ['Not used for writing?'],
  hasPrivateNotes: hasPrivateNotes,
);

WritingSource source(String id, {SessionSummary? summary, String? title}) =>
    WritingSource(
      activityId: id,
      title: title ?? 'Session $id',
      summary: summary ?? summaryOf(id),
    );

const context = WritingContext(
  conferenceName: 'Samlytics Conference 2026',
  role: 'Speaker',
  goals: ['Find data mesh case studies', 'Meet two partners'],
);

/// A tokenizer stand-in: a token per CJK character, four other
/// characters a token.
int cjkTokens(String text) {
  final cjk = text.runes.where((r) => r >= 0x3000 && r <= 0x9fff).length;
  return cjk + ((text.length - cjk) / 4).ceil();
}

void main() {
  group('P3-03 fitWritingSources', () {
    test('P3-03 everything is kept when it fits, in conference order, '
        'without the questions', () {
      final fitted = fitWritingSources([source('a'), source('b')], 10000);
      expect(fitted.sessionIds, ['a', 'b']);
      expect(fitted.leftOut, 0);
      // Every note carries its session's code, so points stay credited to
      // the right speaker.
      expect(fitted.lines.first, '[S1] SESSION: Session a');
      expect(fitted.lines, contains('[S2] POINT: Point 2 of b'));
      expect(fitted.lines, contains('[S1] FOLLOW-UP: Follow-up 0 of a'));
      expect(fitted.lines.every((l) => l.startsWith('[S')), isTrue);
      expect(fitted.lines.any((l) => l.contains('Not used')), isFalse);
    });

    test('P3-03 points are thinned evenly before any session is dropped', () {
      final sources = [
        source('a', summary: summaryOf('a', points: 8, followUps: 0)),
        source('b', summary: summaryOf('b', points: 2, followUps: 0)),
      ];
      final all = fitWritingSources(sources, 100000).lines;
      int tokens(List<String> lines) =>
          lines.fold(0, (n, l) => n + (l.length / 4).ceil() + 1);
      final budget = tokens(all) - 20;
      final fitted = fitWritingSources(sources, budget);
      expect(fitted.leftOut, 0);
      expect(tokens(fitted.lines), lessThanOrEqualTo(budget));
      // The session with the most points gave them up; b keeps its two.
      expect(fitted.lines.where((l) => l.endsWith('of b')).length, 2);
      expect(fitted.lines.where((l) => l.endsWith('of a')).length, lessThan(8));
    });

    test('P3-03 sessions are left out from the middle, so the opening and '
        'close of the conference stay', () {
      final sources = [
        for (final id in ['a', 'b', 'c', 'd', 'e'])
          source(id, summary: summaryOf(id, text: 'Teams win here. ' * 25)),
      ];
      final fitted = fitWritingSources(sources, 120);
      expect(fitted.leftOut, greaterThan(0));
      expect(fitted.sessionIds.first, 'a');
      expect(fitted.sessionIds.last, 'e');
      expect(fitted.sessionIds.length + fitted.leftOut, 5);
    });

    test('P3-03 one oversized session is cut to fit, title included '
        '(Codex review)', () {
      int tokens(List<String> lines) =>
          lines.fold(0, (n, l) => n + (l.length / 4).ceil() + 1);
      final fitted = fitWritingSources([
        source(
          'a',
          title: 'A very long session title ' * 40,
          summary: summaryOf('a', text: 'Data mesh works. ' * 180),
        ),
      ], 60);
      expect(fitted.sessionIds, ['a']);
      expect(tokens(fitted.lines), lessThanOrEqualTo(60));
      expect(fitted.lines.first, startsWith('[S1] SESSION: A very long'));
      // The title is cut before the summary, so summary text still reaches
      // the model (Codex review round 8).
      expect(fitted.lines.join(' '), contains('Data mesh works.'));
    });

    test('P3-03 no session is ever sent as a bare title, however tight '
        'the budget (Codex review rounds 15 and 16)', () {
      final sources = [
        for (final id in ['a', 'b', 'c'])
          source(id, summary: summaryOf(id, text: '', points: 3)),
        source('d', summary: summaryOf('d', text: 'Real content.')),
      ];
      for (final budget in [8, 12, 14, 20, 30, 60]) {
        final fitted = fitWritingSources(sources, budget);
        for (final (i, id) in fitted.sessionIds.indexed) {
          final code =
              '[S${sources.indexWhere((s) => s.activityId == id) + 1}]';
          final content = fitted.lines.where(
            (l) => l.startsWith(code) && !l.startsWith('$code SESSION:'),
          );
          expect(content, isNotEmpty, reason: 'budget $budget, session $i');
        }
        expect(
          fitted.sessionIds.length + fitted.leftOut,
          4,
          reason: 'budget $budget',
        );
      }
    });

    test('P3-03 a points-only session keeps its last point while whole '
        'sessions are left out instead (Codex review round 16)', () {
      final fitted = fitWritingSources([
        for (final id in ['a', 'b', 'c'])
          source(id, summary: summaryOf(id, text: '', points: 3)),
      ], 14);
      expect(fitted.sessionIds, isNotEmpty);
      expect(fitted.lines.any((l) => l.contains('POINT:')), isTrue);
      expect(fitted.sessionIds.length + fitted.leftOut, 3);
    });

    test('P3-03 a session too big on its own does not push out sessions '
        'that fit (Codex review round 17)', () {
      final fitted = fitWritingSources([
        source(
          'a',
          title: 'An enormous session title ' * 40,
          summary: summaryOf('a', text: '', points: 1),
        ),
        source('b', summary: summaryOf('b', text: 'Real content.')),
        source('c', summary: summaryOf('c', text: 'More content.')),
      ], 60);
      expect(fitted.sessionIds, containsAll(['b', 'c']));
      expect(fitted.sessionIds, isNot(contains('a')));
      expect(fitted.leftOut, 1);
    });

    test('P3-03 a single oversized point is shortened to fit, never sent '
        'over budget (Codex review round 21)', () {
      int tokens(List<String> lines) =>
          lines.fold(0, (n, l) => n + (l.length / 4).ceil() + 1);
      final fitted = fitWritingSources([
        source(
          'a',
          summary: SessionSummary(
            activityId: 'a',
            modelId: 'gemma',
            createdAt: DateTime.utc(2026, 12, 1),
            materialFingerprint: 'fp-a',
            summary: '',
            points: [
              SummaryItem(text: 'Teams ship weekly. ' * 150, at: Duration.zero),
            ],
            followUps: const [],
            questions: const [],
          ),
        ),
      ], 80);
      expect(fitted.sessionIds, ['a']);
      expect(tokens(fitted.lines), lessThanOrEqualTo(80));
      expect(fitted.lines.last, startsWith('[S1] POINT: Teams ship weekly.'));
      // Cut between sentences, never inside one (Codex review round 58).
      expect(fitted.lines.last, endsWith('weekly.'));
    });

    test('P3-03 a lone session whose summary cannot fit is written from its '
        'first point (Codex review round 62)', () {
      final fitted = fitWritingSources([
        source(
          'a',
          summary: summaryOf(
            'a',
            text:
                'Teams that publish data products with owners, contracts '
                'and service levels saw adoption rise steadily all year.',
            points: 3,
            followUps: 0,
          ),
        ),
      ], 22);
      expect(fitted.sessionIds, ['a']);
      expect(fitted.lines, contains('[S1] POINT: Point 0 of a'));
      expect(fitted.lines.any((l) => l.contains('SUMMARY')), isFalse);
    });

    test('P3-03 a later point that fits is used when the summary and first '
        'point cannot fit (Codex review round 65)', () {
      const long =
          'Teams that publish data products with owners, contracts and '
          'service levels saw adoption rise steadily all year';
      final fitted = fitWritingSources([
        source(
          'a',
          summary: SessionSummary(
            activityId: 'a',
            modelId: 'gemma',
            createdAt: DateTime.utc(2026, 12, 1),
            materialFingerprint: 'fp-a',
            summary: '$long.',
            // No sentence end inside, so it cannot be shortened.
            points: [
              SummaryItem(text: long, at: Duration.zero),
              SummaryItem(text: 'Small teams win.', at: Duration.zero),
            ],
            followUps: [
              SummaryItem(text: 'Book a follow-up.', at: Duration.zero),
            ],
          ),
        ),
      ], 22);
      expect(fitted.sessionIds, ['a']);
      expect(fitted.lines, contains('[S1] POINT: Small teams win.'));
    });

    test('P3-03 a sentence that fits exactly is kept, not over-trimmed '
        '(Codex review round 64)', () {
      const first =
          'Teams that publish data products with clear owners saw adoption '
          'rise in the year.';
      expect(first.length, 81);
      final fitted = fitWritingSources([
        source(
          'a',
          title: 'A',
          summary: summaryOf('a', text: '$first Go.', points: 0, followUps: 0),
        ),
      ], 30);
      expect(fitted.sessionIds, ['a']);
      expect(fitted.lines, contains('[S1] SUMMARY: $first'));
      // The point fallback is measured the same way.
      final point = fitWritingSources([
        source(
          'b',
          title: 'A',
          summary: SessionSummary(
            activityId: 'b',
            modelId: 'gemma',
            createdAt: DateTime.utc(2026, 12, 1),
            materialFingerprint: 'fp-b',
            summary: '',
            points: [SummaryItem(text: '$first Go.', at: Duration.zero)],
          ),
        ),
      ], 30);
      expect(point.sessionIds, ['b']);
      expect(point.lines.last, '[S1] POINT: $first');
    });

    test('P3-03 when every session is too big, another is tried if the '
        'first cannot be cut to fit (Codex review round 63)', () {
      const long =
          'Teams that publish data products with owners, contracts and '
          'service levels saw adoption rise steadily all year.';
      final fitted = fitWritingSources([
        source(
          'a',
          summary: summaryOf('a', text: long, points: 0, followUps: 0),
        ),
        source(
          'b',
          summary: summaryOf('b', text: long, points: 1, followUps: 0),
        ),
      ], 22);
      expect(fitted.sessionIds, ['b']);
      expect(fitted.leftOut, 1);
      expect(fitted.lines, contains('[S2] POINT: Point 0 of b'));
    });

    test('P3-03 summaries opening with a long sentence are kept whole and '
        'sessions left out instead (Codex review round 59)', () {
      const long =
          'Teams that publish their data products with clear owners, '
          'contracts and service levels saw adoption rise steadily over the '
          'year and fewer incidents reported by downstream users.';
      expect(long.length, greaterThan(100));
      final sources = [
        for (final id in ['a', 'b', 'c', 'd', 'e', 'f', 'g', 'h'])
          source(id, summary: summaryOf(id, text: long)),
      ];
      final fitted = fitWritingSources(sources, 200);
      expect(fitted.sessionIds, isNotEmpty);
      expect(fitted.leftOut, greaterThan(0));
      expect(fitted.lines.where((l) => l.endsWith(long)), isNotEmpty);
    });

    test('P3-03 summaries are shortened at whole sentences, so a figure or a '
        'qualification is never cut (Codex review round 58)', () {
      const claim =
          'Revenue grew to £100,000 in 2025. It fell back in 2026, but only '
          'because of one lost client. Smaller teams win.';
      expect(wholeSentences(claim, 200), claim);
      expect(wholeSentences(claim, 40), 'Revenue grew to £100,000 in 2025.');
      expect(wholeSentences(claim, 20), isEmpty);
      expect(wholeSentences('会議は良かった。次も行く。', 9), '会議は良かった。');
      // An abbreviation is not a sentence end, so a qualification after it
      // is never cut off (Codex review round 60).
      const approved =
          'The product was approved in the U.S. only for clinical trials. '
          'Sales start in 2027.';
      expect(wholeSentences(approved, 50), isEmpty);
      expect(
        wholeSentences(approved, 70),
        'The product was approved in the U.S. only for clinical trials.',
      );
      expect(
        wholeSentences(
          'Costs fell approx. 5 per cent. See Fig. 2 and e.g. Table 3. '
          'More later.',
          40,
        ),
        'Costs fell approx. 5 per cent.',
      );
      expect(wholeSentences('It grew. but only once. Next.', 12), isEmpty);
      final sources = [
        for (final id in ['a', 'b', 'c', 'd', 'e', 'f'])
          source(
            id,
            summary: summaryOf(id, text: '$claim ${'Detail here. ' * 40}'),
          ),
      ];
      final fitted = fitWritingSources(sources, 400);
      final summaries = fitted.lines.where((l) => l.contains('SUMMARY: '));
      expect(summaries, isNotEmpty);
      for (final line in summaries) {
        expect(line, isNot(contains('…')), reason: line);
        expect(line, endsWith('.'), reason: line);
        expect(line, isNot(contains('£100…')));
      }
    });

    test('P3-03 a session cut down to its title alone is not written from '
        '(Codex review round 8)', () {
      final fitted = fitWritingSources([
        source(
          'a',
          title: 'A very long session title ' * 40,
          summary: summaryOf('a', text: 'z' * 3000),
        ),
      ], 9);
      expect(fitted.lines, isEmpty);
      expect(fitted.sessionIds, isEmpty);
    });

    test('P3-03 a large conference is fitted quickly (Codex review round '
        '4)', () {
      final sources = [
        for (var i = 0; i < 60; i++)
          source('s$i', summary: summaryOf('s$i', points: 200, followUps: 50)),
      ];
      final watch = Stopwatch()..start();
      final fitted = fitWritingSources(sources, 1500);
      watch.stop();
      expect(watch.elapsedMilliseconds, lessThan(2000));
      expect(
        fitted.lines.fold<int>(0, (n, l) => n + (l.length / 4).ceil() + 1),
        lessThanOrEqualTo(1500),
      );
    });

    test('P3-03 one session is kept, shortened, while some of its summary '
        'fits', () {
      final fitted = fitWritingSources([
        source('a', summary: summaryOf('a', text: 'Small teams win. ' * 118)),
      ], 20);
      expect(fitted.sessionIds, ['a']);
      expect(fitted.leftOut, 0);
    });
  });

  group('P3-03 cleanWritingAnswer', () {
    test('P3-03 removes the chatter small models add around a draft', () {
      expect(
        cleanWritingAnswer(
          "Okay, here's a LinkedIn post drafted from the notes:\n\n---\n\n"
          'I learned three things.\n\nSecond paragraph.\n\n– [Your Name]\n\n'
          '#Data\n\n---\n\nLet me know if you would like me to refine this!',
        ),
        'I learned three things.\n\nSecond paragraph.\n\n#Data',
      );
    });

    test('P3-03 keeps a closing question to readers, removes an offer to '
        'revise (Codex review round 5)', () {
      const kept =
          'Smaller teams win.\n\nWould you like to see this in your '
          'industry?';
      expect(cleanWritingAnswer(kept), kept);
      expect(
        cleanWritingAnswer(
          'Smaller teams win.\n\nWould you like me to refine this further?',
        ),
        'Smaller teams win.',
      );
    });

    test('P3-03 keeps a reader call to action; a boilerplate-only answer '
        'becomes empty (Codex review round 6)', () {
      const kept =
          'Smaller teams win.\n\nLet me know what your team is doing about '
          'this.';
      expect(cleanWritingAnswer(kept), kept);
      expect(cleanWritingAnswer("Okay, here's a draft:"), isEmpty);
      expect(
        cleanWritingAnswer('Let me know if you would like any changes.'),
        isEmpty,
      );
    });

    test(
      'P3-03 the writer itself keeps private material out of the public '
      'kinds, and the briefing still gets it (Codex review round 40)',
      () async {
        final private = WritingSource(
          activityId: 'p',
          title: 'Private chat',
          summary: summaryOf('p', text: 'Secret plan.'),
          isPrivate: true,
        );
        final thoughts = source(
          't',
          summary: summaryOf(
            't',
            text: 'My private view.',
            hasPrivateNotes: true,
          ),
        );
        final unknown = source(
          'u',
          summary: summaryOf('u', text: 'Unrecorded.', hasPrivateNotes: null),
        );
        final engine = FakeTextGenerationEngine(respond: (_) => 'Draft text.');
        final post = await ConferenceWriter(engine: engine).write(
          WritingKind.linkedin,
          conferenceId: 'conf-1',
          context: context,
          sources: [source('a'), private, thoughts, unknown],
        );
        expect(post.sessionIds, ['a']);
        for (final secret in [
          'Secret plan.',
          'My private view.',
          'Unrecorded.',
        ]) {
          expect(engine.requests.single.prompt, isNot(contains(secret)));
        }
        await expectLater(
          ConferenceWriter(
            engine: FakeTextGenerationEngine(respond: (_) => 'x'),
          ).write(
            WritingKind.blog,
            conferenceId: 'conf-1',
            context: context,
            sources: [private, thoughts],
          ),
          throwsA(isA<NothingToWriteFromException>()),
        );
        final brief =
            await ConferenceWriter(
              engine: FakeTextGenerationEngine(respond: (_) => 'Brief.'),
            ).write(
              WritingKind.briefing,
              conferenceId: 'conf-1',
              context: context,
              sources: [source('a'), private],
            );
        expect(brief.sessionIds, ['a', 'p']);
        expect(brief.privateSessionIds, ['p']);

        // A source the caller did not mark private still counts when its
        // summary holds private thoughts (Codex review round 41).
        final unmarked =
            await ConferenceWriter(
              engine: FakeTextGenerationEngine(respond: (_) => 'Brief.'),
            ).write(
              WritingKind.briefing,
              conferenceId: 'conf-1',
              context: context,
              sources: [source('a'), thoughts],
            );
        expect(unmarked.privateSessionIds, ['t']);
      },
    );

    test('P3-03 the writer asks nothing of the model once a recording has '
        'started (Codex review round 45)', () async {
      final engine = FakeTextGenerationEngine(respond: (_) => 'Draft.');
      await expectLater(
        ConferenceWriter(engine: engine, blocked: () => true).write(
          WritingKind.linkedin,
          conferenceId: 'conf-1',
          context: context,
          sources: [source('a')],
        ),
        throwsA(isA<WritingBlockedByRecordingException>()),
      );
      expect(engine.requests, isEmpty);
    });

    test('P3-03 a boilerplate-only answer keeps the old draft: the writer '
        'refuses it (Codex review round 6)', () async {
      final writer = ConferenceWriter(
        engine: FakeTextGenerationEngine(
          respond: (_) => "Sure, here's the post:",
        ),
      );
      await expectLater(
        writer.write(
          WritingKind.linkedin,
          conferenceId: 'conf-1',
          context: context,
          sources: [source('a')],
        ),
        throwsA(isA<EmptyWritingException>()),
      );
    });

    test('P3-03 leaves real writing alone', () {
      const draft =
          '# Briefing\n\nHere is what we learned:\n- One\n- Two\n\n'
          'Feel the difference in practice.';
      expect(cleanWritingAnswer('  $draft  '), draft);
      expect(cleanWritingAnswer('Sure: one line only'), 'Sure: one line only');
    });

    test('P3-03 a real opening or call to action is kept; only lines about '
        'the draft go (Codex review round 10)', () {
      const writing =
          "Here's what I learned at the conference:\n\nSmaller teams win.\n\n"
          'Feel free to ask questions about our approach.';
      expect(cleanWritingAnswer(writing), writing);
      // An invitation to readers is writing, not chatter (round 11).
      const invite =
          'Smaller teams win.\n\nLet me know if you want to collaborate on '
          'these ideas.';
      expect(cleanWritingAnswer(invite), invite);
      // Round 12: openings that name a draft word, and reader invitations
      // that mention changes, are writing too.
      for (final kept in [
        "Here's what the briefing taught me:\n\nSmaller teams win.",
        'Here is what changed after the product launch announcement blog '
            'post:\n\nSmaller teams win.',
        'Smaller teams win.\n\nLet me know if these changes have affected '
            'your team.',
        'Smaller teams win.\n\nWould you like to see this in your industry?',
        // Round 19: a real question to readers, naming no draft.
        'Smaller teams win.\n\nShould I change how I measure customer '
            'retention?',
        // Round 24: a question to readers that starts like the offer.
        "Smaller teams win.\n\nLet me know if there's anything else your "
            'team learned at the conference.',
        // Round 20: first-person questions are writing.
        'Smaller teams win.\n\nShould I make this a priority for my team?',
        'Smaller teams win.\n\nShall I change this before next quarter?',
        'Smaller teams win.\n\nWould you like me to add you to the '
            'speaker list?',
        // Round 13: an offer to readers, not to revise the draft.
        'Smaller teams win.\n\nLet me know if you want me to share my '
            'slides.',
        // Round 47: a question to readers that starts like a style offer.
        'Smaller teams win.\n\nWould you like me to make it more '
            'accessible for your team?',
        'Smaller teams win.\n\nLet me know if you would like me to make '
            'this simpler for new starters to follow.',
        // Round 49: an offer to readers that starts like a revision offer.
        'Smaller teams win.\n\nWould you like me to tailor this training '
            'for your team?',
        'Smaller teams win.\n\nLet me know if you want me to polish the '
            'post-event survey with your input.',
        // Round 50: calls to action that start like the closing offers.
        "Smaller teams win.\n\nLet me know if you'd like any changes to "
            'the proposed roadmap before Friday.',
        'Smaller teams win.\n\nFeel free to change the tone of your next '
            'team meeting.',
      ]) {
        expect(cleanWritingAnswer(kept), kept);
      }
      for (final chatter in [
        'Below is a draft:',
        'Okay, here is your LinkedIn post:',
        'Let me know if you would like me to shorten it.',
        "Let me know if there's anything else.",
        'Would you like me to tailor it for a technical audience?',
        'Would you like me to make it more formal?',
        'Would you like me to make this a bit shorter?',
        'Would you like me to refine it further?',
        "Let me know if you'd like any changes to the post.",
        'Feel free to edit the draft as needed.',
        'Let me know if you would like me to adjust the tone for a '
            'senior audience.',
        'Let me know if you would like me to make it more concise.',
        'Feel free to tweak the wording.',
      ]) {
        expect(
          cleanWritingAnswer('Smaller teams win.\n\n$chatter'),
          chatter.endsWith(':')
              ? 'Smaller teams win.\n\n$chatter'
              : 'Smaller teams win.',
          reason: chatter,
        );
        if (chatter.endsWith(':')) {
          expect(
            cleanWritingAnswer('$chatter\n\nSmaller teams win.'),
            'Smaller teams win.',
            reason: chatter,
          );
        }
      }
      expect(
        cleanWritingAnswer('Smaller teams win.\n\nI hope this helps!'),
        'Smaller teams win.',
      );
      expect(
        cleanWritingAnswer(
          "Sure, here's the briefing:\n\nSmaller teams win.\n\n"
          'Feel free to adjust the tone.',
        ),
        'Smaller teams win.',
      );
    });
  });

  group('P3-03 WritingDraft', () {
    WritingDraft draft() => WritingDraft(
      conferenceId: 'conf-1',
      kind: WritingKind.linkedin,
      modelId: 'gemma',
      createdAt: DateTime.utc(2026, 12, 22, 9),
      text: 'Three things I learned',
      sourcesFingerprint: 'abc',
      sessionIds: const ['a', 'b'],
      sessionsLeftOut: 1,
    );

    test('P3-03 round trip, and an edit is marked as edited', () {
      final edited = draft().withText('My own words');
      final back = WritingDraft.fromJson(edited.toJson());
      expect(back.kind, WritingKind.linkedin);
      expect(back.text, 'My own words');
      expect(back.edited, isTrue);
      expect(back.sessionIds, ['a', 'b']);
      expect(back.sessionsLeftOut, 1);
      expect(back.createdAt, DateTime.utc(2026, 12, 22, 9));
    });

    test('P3-03 unreadable or unknown files are refused', () {
      final json = draft().toJson();
      expect(
        () => WritingDraft.fromJson({...json, 'kind': 'tweet'}),
        throwsFormatException,
      );
      expect(
        () => WritingDraft.fromJson({...json, 'text': '  '}),
        throwsFormatException,
      );
      expect(
        () => WritingDraft.fromJson({...json, 'schema': 2}),
        throwsFormatException,
      );
      expect(() => WritingDraft.fromJson('nope'), throwsFormatException);
      // No sessions would skip the privacy check (Codex review round 5).
      expect(
        () => WritingDraft.fromJson({...json, 'sessionIds': <String>[]}),
        throwsFormatException,
      );
    });

    test('P3-03 the sources fingerprint changes when a summary is '
        'rewritten, added or reordered', () {
      final a = source('a');
      final b = source('b');
      final base = writingSourcesFingerprint([a, b], context: context);
      // Order matters: it sets the session codes (Codex review round 18).
      expect(writingSourcesFingerprint([b, a], context: context), isNot(base));
      expect(writingSourcesFingerprint([a, b], context: context), base);
      expect(
        writingSourcesFingerprint([
          a,
          source('b', summary: summaryOf('b', at: DateTime.utc(2026, 12, 2))),
        ], context: context),
        isNot(base),
      );
      expect(
        writingSourcesFingerprint([a, b, source('c')], context: context),
        isNot(base),
      );
      // The conference details shape the draft too (round 16).
      for (final changed in const [
        WritingContext(
          conferenceName: 'Renamed',
          role: 'Speaker',
          goals: ['Find data mesh case studies', 'Meet two partners'],
        ),
        WritingContext(
          conferenceName: 'Samlytics Conference 2026',
          role: 'Exhibitor',
          goals: ['Find data mesh case studies', 'Meet two partners'],
        ),
        WritingContext(
          conferenceName: 'Samlytics Conference 2026',
          role: 'Speaker',
          goals: ['Meet two partners'],
        ),
      ]) {
        expect(
          writingSourcesFingerprint([a, b], context: changed),
          isNot(base),
        );
      }
    });
  });

  group('P3-03 ConferenceWriter', () {
    test('P3-03 one request with the conference, role, goals and session '
        'notes; the draft records what it used', () async {
      final engine = FakeTextGenerationEngine(
        respond: (_) => '  # Briefing\n- Smaller teams win  ',
      );
      final draft =
          await ConferenceWriter(
            engine: engine,
            clock: () => DateTime.utc(2026, 12, 22),
          ).write(
            WritingKind.briefing,
            conferenceId: 'conf-1',
            context: context,
            sources: [source('a'), source('b')],
          );
      expect(engine.requests, hasLength(1));
      final request = engine.requests.single;
      expect(request.prompt, contains('Conference: Samlytics Conference 2026'));
      expect(request.prompt, contains('Attendee role: Speaker'));
      expect(request.prompt, contains('- Find data mesh case studies'));
      expect(request.prompt, contains('SESSION: Session b'));
      expect(request.system, contains('Do not invent quotations'));
      expect(request.system, contains('Key findings'));
      expect(request.maxOutputTokens, WritingKind.briefing.answerTokens);
      expect(draft.text, '# Briefing\n- Smaller teams win');
      expect(draft.kind, WritingKind.briefing);
      expect(draft.modelId, 'fake-model');
      expect(draft.sessionIds, ['a', 'b']);
      expect(draft.edited, isFalse);
      expect(
        draft.sourcesFingerprint,
        writingSourcesFingerprint([source('a'), source('b')], context: context),
      );
    });

    test('P3-03 on a small context the answer is capped and the length '
        'asked for shrinks with it', () async {
      final engine = FakeTextGenerationEngine(
        respond: (_) => 'Draft',
        contextTokens: 2048,
      );
      final writer = ConferenceWriter(engine: engine);
      expect(writer.answerTokensFor(WritingKind.blog), 921);
      expect(writer.answerTokensFor(WritingKind.linkedin), 400);
      await writer.write(
        WritingKind.blog,
        conferenceId: 'conf-1',
        context: context,
        sources: [source('a')],
      );
      expect(engine.requests.single.maxOutputTokens, 921);
      expect(engine.requests.single.system, contains('about 614 words'));
    });

    test(
      'P3-03 dense text is checked with the model tokenizer and the '
      'notes refitted, so the request fits (Codex review round 25)',
      () async {
        // Two characters a token: twice as dense as the fit's estimate.
        final engine = FakeTextGenerationEngine(
          respond: (_) => 'Draft',
          contextTokens: 2048,
        )..tokens = (text) => (text.length / 2).ceil();
        final writer = ConferenceWriter(engine: engine);
        await writer.write(
          WritingKind.linkedin,
          conferenceId: 'conf-1',
          context: context,
          sources: [
            for (var i = 0; i < 12; i++)
              source(
                's$i',
                summary: summaryOf('s$i', text: 'Teams ship. ' * 50),
              ),
          ],
        );
        final request = engine.requests.single;
        expect(
          engine.tokens(request.system) +
              engine.tokens(request.prompt) +
              request.maxOutputTokens,
          lessThanOrEqualTo(2048),
        );
      },
    );

    test('P3-03 very dense text (a token a character) still gets a smaller '
        'selection, not a refusal (Codex review round 26)', () async {
      final engine = FakeTextGenerationEngine(
        respond: (_) => 'Draft',
        contextTokens: 2048,
      )..tokens = (text) => text.length;
      final draft = await ConferenceWriter(engine: engine).write(
        WritingKind.linkedin,
        conferenceId: 'conf-1',
        context: const WritingContext(conferenceName: 'Expo'),
        sources: [
          for (var i = 0; i < 6; i++)
            source('s$i', summary: summaryOf('s$i', text: '字字字字。' * 40)),
        ],
      );
      final request = engine.requests.single;
      expect(draft.sessionIds, isNotEmpty);
      expect(
        engine.tokens(request.system) +
            engine.tokens(request.prompt) +
            request.maxOutputTokens,
        lessThanOrEqualTo(2048),
      );
    });

    test('P3-03 dense goals are trimmed by their measured cost, so a '
        'session still fits (Codex review round 27)', () async {
      final engine = FakeTextGenerationEngine(
        respond: (_) => 'Draft',
        contextTokens: 2048,
      )..tokens = cjkTokens;
      final draft = await ConferenceWriter(engine: engine).write(
        WritingKind.linkedin,
        conferenceId: 'conf-1',
        context: WritingContext(
          conferenceName: 'Expo',
          goals: [for (var i = 0; i < 40; i++) '目標$i${'字' * 60}'],
        ),
        sources: [source('a', summary: summaryOf('a', text: '字' * 100))],
      );
      final request = engine.requests.single;
      expect(draft.sessionIds, ['a']);
      expect(request.prompt, contains('目標0'));
      expect(request.prompt, isNot(contains('目標39')));
      expect(
        engine.tokens(request.system) +
            engine.tokens(request.prompt) +
            request.maxOutputTokens,
        lessThanOrEqualTo(2048),
      );
    });

    test('P3-03 a tokenizer that fails falls back to the estimate', () async {
      final engine = FakeTextGenerationEngine(respond: (_) => 'Draft')
        ..tokens = (_) => throw StateError('no tokenizer');
      final draft = await ConferenceWriter(engine: engine).write(
        WritingKind.briefing,
        conferenceId: 'conf-1',
        context: context,
        sources: [source('a')],
      );
      expect(draft.text, 'Draft');
    });

    test(
      'P3-03 without the tokenizer, dense notes are fitted under a byte '
      'bound, or the write is declined (Codex review rounds 51 and 52)',
      () async {
        final dense = [
          for (final id in ['a', 'b', 'c', 'd'])
            source(id, summary: summaryOf(id, text: '会議です。' * 240)),
        ];
        final engine = FakeTextGenerationEngine(
          respond: (_) => 'Draft',
          contextTokens: 8192,
        )..tokens = (_) => throw StateError('no tokenizer');
        await ConferenceWriter(engine: engine).write(
          WritingKind.briefing,
          conferenceId: 'conf-1',
          context: context,
          sources: dense,
        );
        final request = engine.requests.single;
        // No tokenizer counts more than a token per UTF-8 byte.
        expect(
          utf8.encode(request.system).length +
              utf8.encode(request.prompt).length +
              request.maxOutputTokens,
          lessThanOrEqualTo(8192),
        );
        // A context too small to size safely is declined, not guessed.
        final small = FakeTextGenerationEngine(
          respond: (_) => 'Draft',
          contextTokens: 2048,
        )..tokens = (_) => throw StateError('no tokenizer');
        await expectLater(
          ConferenceWriter(engine: small).write(
            WritingKind.briefing,
            conferenceId: 'conf-1',
            context: context,
            sources: dense,
          ),
          throwsStateError,
        );
        expect(small.requests, isEmpty);
      },
    );

    test('P3-03 without the tokenizer, dense goals are trimmed by the byte '
        'bound so the notes still fit (Codex review round 63)', () async {
      final engine = FakeTextGenerationEngine(
        respond: (_) => 'Draft',
        contextTokens: 8192,
      )..tokens = (_) => throw StateError('no tokenizer');
      final draft = await ConferenceWriter(engine: engine).write(
        WritingKind.briefing,
        conferenceId: 'conf-1',
        context: WritingContext(
          conferenceName: 'Samlytics Conference 2026',
          goals: [for (var i = 0; i < 40; i++) '会議の目標$i${'を探す' * 25}'],
        ),
        sources: [source('a')],
      );
      expect(draft.sessionIds, ['a']);
      final request = engine.requests.single;
      expect(
        utf8.encode(request.system).length +
            utf8.encode(request.prompt).length +
            request.maxOutputTokens,
        lessThanOrEqualTo(8192),
      );
    });

    test('P3-03 very long goals are bounded, priority goals first, and '
        'never crowd the notes out (Codex review round 25)', () async {
      final engine = FakeTextGenerationEngine(
        respond: (_) => 'Draft',
        contextTokens: 2048,
      );
      final draft = await ConferenceWriter(engine: engine).write(
        WritingKind.briefing,
        conferenceId: 'conf-1',
        context: WritingContext(
          conferenceName: 'Samlytics Conference 2026',
          goals: [for (var i = 0; i < 200; i++) 'Goal $i ${'y' * 150}'],
        ),
        sources: [source('a')],
      );
      final prompt = engine.requests.single.prompt;
      expect(draft.sessionIds, ['a']);
      expect(prompt, contains('Goal 0 '));
      expect(prompt, isNot(contains('Goal 199 ')));
      expect(prompt, contains('[S1] SUMMARY:'));
    });

    test('P3-03 no summaries, an empty answer and a context too small are '
        'refused', () async {
      final writer = ConferenceWriter(
        engine: FakeTextGenerationEngine(respond: (_) => '   '),
      );
      await expectLater(
        writer.write(
          WritingKind.outline,
          conferenceId: 'conf-1',
          context: context,
          sources: const [],
        ),
        throwsA(isA<NothingToWriteFromException>()),
      );
      await expectLater(
        writer.write(
          WritingKind.outline,
          conferenceId: 'conf-1',
          context: context,
          sources: [source('a')],
        ),
        throwsA(isA<EmptyWritingException>()),
      );
      final tiny = ConferenceWriter(
        engine: FakeTextGenerationEngine(
          respond: (_) => 'x',
          contextTokens: 600,
        ),
      );
      await expectLater(
        tiny.write(
          WritingKind.outline,
          conferenceId: 'conf-1',
          context: context,
          sources: [source('a')],
        ),
        throwsStateError,
      );
    });

    test('P3-03 Stop cancels the request', () async {
      final engine = FakeTextGenerationEngine(respond: (_) => 'Draft')
        ..gate = Completer<void>();
      final writer = ConferenceWriter(engine: engine);
      final writing = writer.write(
        WritingKind.linkedin,
        conferenceId: 'conf-1',
        context: context,
        sources: [source('a')],
      );
      final expectation = expectLater(
        writing,
        throwsA(isA<TextGenerationCancelledException>()),
      );
      await Future<void>.delayed(Duration.zero);
      await writer.cancel();
      await expectation;
    });
  });
}
