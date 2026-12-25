import 'dart:collection';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'session_material.dart' show estimateTokens;
import 'session_summary.dart';

/// A piece of writing made from a conference's session summaries (P3-03,
/// BUILD_GUIDE 15.2). Every kind is a draft for the user to check and edit;
/// nothing is ever published by the app.
enum WritingKind {
  briefing(
    'briefing',
    'Briefing note',
    answerTokens: 700,
    words: 450,
    allowsPrivate: true,
    brief:
        'Write a one-page briefing note for colleagues who did not attend. '
        'Use these headings: Context, Key findings, Implications for us, '
        'Recommended actions. Keep each finding short and say which session '
        'it came from.',
  ),
  linkedin(
    'linkedin',
    'LinkedIn post',
    answerTokens: 400,
    words: 200,
    brief:
        'Write a LinkedIn post of 150 to 250 words in the first person, as '
        'the attendee. Build it around two or three takeaways tied to their '
        'goals, naming the speaker or session each one came from. Write '
        'flowing paragraphs: no headings and no bullet points. Plain, warm '
        'and specific. At most three hashtags, on the last line. No '
        'confidential content.',
  ),
  outline(
    'outline',
    'Presentation outline',
    answerTokens: 800,
    words: 500,
    brief:
        'Write a presentation outline of 10 to 12 slides for the attendee to '
        'give back at work. One idea per slide. For each slide give a short '
        'title line starting with "Slide N:", then two or three bullet '
        'points, then a line starting with "From:" naming the session or '
        'sessions it comes from.',
  ),
  blog(
    'blog',
    'Blog draft',
    answerTokens: 1500,
    words: 1000,
    brief:
        'Write a blog post with a clear argument, a title, a short opening, '
        'three to five sections with headings, and a closing. Link sections '
        'to the sessions they draw on. End with a "Sources" list of the '
        'session titles used.',
  );

  const WritingKind(
    this.key,
    this.label, {
    required this.answerTokens,
    required this.words,
    required this.brief,
    this.allowsPrivate = false,
  });

  /// Stable name used in file names; never change it.
  final String key;
  final String label;

  /// Answer room when the model's context allows it.
  final int answerTokens;

  /// Target length at full [answerTokens].
  final int words;
  final String brief;

  /// True for the internal briefing only: it may use private sessions, as
  /// it is for colleagues, not for publishing (owner decision, P3-03). The
  /// public kinds never do (BUILD_GUIDE 15.1).
  final bool allowsPrivate;

  static WritingKind? fromKey(String key) {
    for (final k in values) {
      if (k.key == key) return k;
    }
    return null;
  }
}

/// One session's saved summary, as material for writing.
class WritingSource {
  const WritingSource({
    required this.activityId,
    required this.title,
    required this.summary,
    this.isPrivate = false,
  });

  final String activityId;
  final String title;
  final SessionSummary summary;

  /// A private session: only kinds with [WritingKind.allowsPrivate] use it.
  final bool isPrivate;
}

/// The conference context every kind is written for.
class WritingContext {
  const WritingContext({
    required this.conferenceName,
    this.role,
    this.goals = const [],
  });

  final String conferenceName;

  /// The attendee's role, for example "Speaker", or null.
  final String? role;

  /// Goals with priority goals first.
  final List<String> goals;
}

/// A draft written by the model, then possibly edited by the user.
class WritingDraft {
  WritingDraft({
    required this.conferenceId,
    required this.kind,
    required this.modelId,
    required DateTime createdAt,
    required this.text,
    required this.sourcesFingerprint,
    required List<String> sessionIds,
    this.sessionsLeftOut = 0,
    this.edited = false,
    List<String>? privateSessionIds,
    Map<String, String>? materialFingerprints,
  }) : createdAt = createdAt.toUtc(),
       materialFingerprints = materialFingerprints == null
           ? null
           : Map.unmodifiable(materialFingerprints),
       sessionIds = List.unmodifiable(sessionIds),
       privateSessionIds = privateSessionIds == null
           ? null
           : List.unmodifiable(privateSessionIds) {
    if (text.trim().isEmpty) throw ArgumentError('Empty draft');
    // Every draft is written from at least one session; an empty list would
    // let a draft skip the privacy check that compares its sessions.
    if (this.sessionIds.isEmpty) throw ArgumentError('Draft without sessions');
  }

  final String conferenceId;
  final WritingKind kind;
  final String modelId;
  final DateTime createdAt;
  final String text;

  /// [writingSourcesFingerprint] of the summaries it was written from; a
  /// different value now means summaries were added or changed since.
  final String sourcesFingerprint;

  /// Sessions whose summaries were given to the model.
  final List<String> sessionIds;

  /// Sessions dropped because the material did not fit the model.
  final int sessionsLeftOut;

  /// True once the user changed the text.
  final bool edited;

  /// Sessions given to the model that were private or whose summary may
  /// hold private notes. Null for a draft saved before this was recorded:
  /// not known, so treated as private.
  final List<String>? privateSessionIds;

  /// For each session given to the model, the
  /// [SessionSummary.materialFingerprint] of the summary used: what the
  /// session held when it was summarised. Exports compare it with the
  /// session now, so a draft from before speech was cut is left out. Null
  /// for a draft saved before this was recorded (Codex review round 34).
  final Map<String, String>? materialFingerprints;

  /// True unless the draft is known to use no private material.
  bool get mayUsePrivate =>
      privateSessionIds == null || privateSessionIds!.isNotEmpty;

  WritingDraft withText(String value) => WritingDraft(
    conferenceId: conferenceId,
    kind: kind,
    modelId: modelId,
    createdAt: createdAt,
    text: value,
    sourcesFingerprint: sourcesFingerprint,
    sessionIds: sessionIds,
    sessionsLeftOut: sessionsLeftOut,
    edited: true,
    privateSessionIds: privateSessionIds,
    materialFingerprints: materialFingerprints,
  );

  Map<String, Object> toJson() => {
    'schema': 1,
    'conferenceId': conferenceId,
    'kind': kind.key,
    'modelId': modelId,
    'createdAt': createdAt.toIso8601String(),
    'text': text,
    'sourcesFingerprint': sourcesFingerprint,
    'sessionIds': sessionIds,
    'sessionsLeftOut': sessionsLeftOut,
    'edited': edited,
    'privateSessionIds': ?privateSessionIds,
    'materialFingerprints': ?materialFingerprints,
  };

  factory WritingDraft.fromJson(Object? json) {
    if (json is! Map<String, dynamic> ||
        json['schema'] != 1 ||
        json['conferenceId'] is! String ||
        json['kind'] is! String ||
        json['modelId'] is! String ||
        json['createdAt'] is! String ||
        json['text'] is! String ||
        json['sourcesFingerprint'] is! String ||
        json['sessionIds'] is! List ||
        json['sessionsLeftOut'] is! int ||
        json['edited'] is! bool ||
        (json['privateSessionIds'] != null &&
            (json['privateSessionIds'] is! List ||
                (json['privateSessionIds'] as List).any(
                  (i) => i is! String,
                ))) ||
        (json['materialFingerprints'] != null &&
            (json['materialFingerprints'] is! Map ||
                (json['materialFingerprints'] as Map).values.any(
                  (v) => v is! String,
                )))) {
      throw const FormatException('Invalid writing draft');
    }
    final kind = WritingKind.fromKey(json['kind'] as String);
    final created = DateTime.tryParse(json['createdAt'] as String);
    final ids = json['sessionIds'] as List;
    if (kind == null || created == null || ids.any((i) => i is! String)) {
      throw const FormatException('Invalid writing draft');
    }
    try {
      return WritingDraft(
        conferenceId: json['conferenceId'] as String,
        kind: kind,
        modelId: json['modelId'] as String,
        createdAt: created,
        text: json['text'] as String,
        sourcesFingerprint: json['sourcesFingerprint'] as String,
        sessionIds: ids.cast<String>(),
        sessionsLeftOut: json['sessionsLeftOut'] as int,
        edited: json['edited'] as bool,
        privateSessionIds: (json['privateSessionIds'] as List?)?.cast<String>(),
        materialFingerprints: (json['materialFingerprints'] as Map?)
            ?.cast<String, String>(),
      );
    } on ArgumentError {
      throw const FormatException('Invalid writing draft');
    }
  }
}

/// True for a draft written by a 1-billion-parameter model such as Gemma 3
/// 1B (`gemma-3-1b-it-q4`). In the P3-03 trial it credited points to the
/// wrong session, so its drafts carry a stronger warning.
bool isSmallWritingModel(String modelId) =>
    RegExp(r'(^|[-_])1b([-_]|$)').hasMatch(modelId.toLowerCase());

/// Changes when a summary is added, removed or rewritten, a title changes,
/// or the conference name, attendee role or goals change: all of them shape
/// the draft (Codex review round 16).
String writingSourcesFingerprint(
  List<WritingSource> sources, {
  required WritingContext context,
}) {
  final parts = [
    'CONTEXT|${context.conferenceName}|${context.role ?? ''}|'
        '${context.goals.join('|')}',
    // In the order given (conference order): it sets the session codes and
    // which sessions are left out, so a reorder makes the draft stale
    // (Codex review round 18).
    for (final s in sources)
      '${s.activityId}|${s.title}|${s.summary.createdAt.toIso8601String()}|'
          '${s.summary.materialFingerprint}${s.isPrivate ? '|private' : ''}',
  ];
  return sha256.convert(utf8.encode(parts.join('\n'))).toString();
}

/// The system prompt for [kind], asking for about [words] words.
String writingSystemPrompt(WritingKind kind, int words) =>
    'You help a conference attendee turn their own session notes into a '
    'draft they will check and edit before using it.\n'
    '${kind.brief}\n'
    'Aim for about $words words.\n'
    'Rules:\n'
    '- Use only the session notes given. Do not invent quotations, speakers, '
    'statistics, companies or outcomes. If the notes do not support a '
    'point, leave it out.\n'
    '- Each note starts with a session code such as [S2]. Credit a point '
    'only to the session whose code it carries. Never present what a '
    'speaker said or saw as the attendee\'s own experience.\n'
    '- Keep what a speaker said apart from your own suggestions; mark '
    'suggestions as suggestions.\n'
    '- Tie the writing to the attendee\'s goals where the notes allow it.\n'
    '- Plain British English, short sentences. Use "#" for headings and "-" '
    'for bullet points where the format has them.\n'
    '- Start with the writing itself. No greeting, no sign-off, no '
    'placeholders such as [Your Name], no comments about the draft.';

/// A possible sentence end: a full stop, ! or ? and the space after it, or
/// a CJK full stop. "3.5" and "£100,000" hold none.
final _sentenceEnd = RegExp(r'[.!?](?=\s|$)|[。！？]');

/// What must start the next sentence: a capital, a digit or a quote.
final _sentenceStart = RegExp(r'^\s+["“‘(]?[A-Z0-9]');

/// The word before a full stop that marks an abbreviation, not an end:
/// initials ("U.S.", "J."), dotted words ("e.g.") and common titles.
final _abbreviation = RegExp(
  r'(^|[\s(])([A-Za-z]|[A-Za-z]\.([A-Za-z]\.?)+|Mr|Mrs|Ms|Dr|Prof|St|Inc|'
  r'Ltd|Co|Corp|vs|etc|approx|No|Fig|Jan|Feb|Mar|Apr|Jun|Jul|Aug|Sep|Sept|'
  r'Oct|Nov|Dec)\.$',
);

/// The whole sentences of [text] that fit in [max] characters: empty when
/// even the first is longer. A summary is never cut inside a claim, so a
/// figure or a qualification cannot be changed by the cut (Codex review
/// round 58). A full stop ends a sentence only before a capital, a digit
/// or the end, and never after an abbreviation, so "approved in the U.S.
/// only for trials" stays whole (Codex review round 60).
String wholeSentences(String text, int max) {
  if (text.length <= max) return text;
  var end = 0;
  for (final e in _sentenceEnds(text)) {
    if (e > max) break;
    end = e;
  }
  return text.substring(0, end).trimRight();
}

/// Where each sentence of [text] ends, in order (see [wholeSentences]).
Iterable<int> _sentenceEnds(String text) sync* {
  for (final m in _sentenceEnd.allMatches(text)) {
    final mark = text[m.start];
    if (mark == '.' || mark == '!' || mark == '?') {
      final rest = text.substring(m.end);
      if (rest.trim().isNotEmpty && !_sentenceStart.hasMatch(rest)) continue;
      if (mark == '.' && _abbreviation.hasMatch(text.substring(0, m.end))) {
        continue;
      }
    }
    yield m.end;
  }
}

/// The longest whole-sentence start of [text] that [fits] accepts, or
/// null when none does. Each candidate is measured, not estimated, so a
/// sentence that fits is never dropped (Codex review round 64).
String? _longestFitting(
  String text,
  bool Function(String candidate) fits, {
  int minLength = 0,
}) {
  String? best;
  for (final end in _sentenceEnds(text)) {
    if (end <= minLength) continue;
    final candidate = text.substring(0, end).trimRight();
    if (!fits(candidate)) break;
    best = candidate;
  }
  return best;
}

/// [context] bounded to about [maxTokens] (Codex review round 25): the
/// name and role are cut to a sensible length and goals are kept in their
/// given order (priority goals first) while they fit, so long goals cannot
/// crowd the session notes out of the model.
WritingContext fitWritingContext(WritingContext context, int maxTokens) {
  String cut(String text, int max) =>
      text.length <= max ? text : '${text.substring(0, max)}…';
  final name = cut(_oneLine(context.conferenceName), 120);
  final role = context.role == null ? null : cut(_oneLine(context.role!), 60);
  final goals = <String>[];
  var used = estimateTokens(
    writingPrompt(WritingContext(conferenceName: name, role: role), const []),
  );
  for (final goal in context.goals) {
    final line = cut(_oneLine(goal), 200);
    final cost = estimateTokens('- $line') + 1;
    if (used + cost > maxTokens) break;
    goals.add(line);
    used += cost;
  }
  return WritingContext(conferenceName: name, role: role, goals: goals);
}

/// The user turn: conference context, then the fitted session notes.
String writingPrompt(WritingContext context, List<String> lines) {
  final goals = context.goals.isEmpty
      ? 'none given'
      : context.goals.map((g) => '\n- $g').join();
  return 'Conference: ${context.conferenceName}\n'
      'Attendee role: ${context.role ?? 'not given'}\n'
      'Attendee goals: $goals\n\n'
      'Session notes, in the order the sessions took place:\n'
      '${lines.join('\n')}';
}

/// Session notes as lines, fitted to [budget] tokens (P3-03). Points and
/// follow-ups are thinned first, evenly, taking from the session with the
/// most left; then each session's summary is shortened; only then are
/// whole sessions left out, from the middle of the conference outwards so
/// its opening and close stay. Returns the lines, the sessions kept and how
/// many were left out.
({List<String> lines, List<String> sessionIds, int leftOut}) fitWritingSources(
  List<WritingSource> sources,
  int budget,
) {
  final blocks = [
    for (final (i, s) in sources.indexed)
      _Block(
        s.activityId,
        '[S${i + 1}]',
        'SESSION: ${_oneLine(s.title)}',
        _oneLine(s.summary.summary),
        [
          for (final p in s.summary.points) 'POINT: ${_oneLine(p.text)}',
          for (final f in s.summary.followUps) 'FOLLOW-UP: ${_oneLine(f.text)}',
        ],
      ),
  ];
  int total() => blocks.fold(0, (n, b) => n + b.tokens);

  // Each removal subtracts the item's cached cost from a running total, so
  // a large conference is not recounted note by note (Codex review).
  var running = total();
  // The next point goes from the session with the most left (the earliest
  // on a tie). Sessions are bucketed by how many they have left, so each
  // removal is found without scanning the conference (Codex review round
  // 23). A session without summary text keeps its last point: removing it
  // would leave a bare title, and whole sessions are left out later
  // instead (round 16).
  int keepOf(_Block b) => b.summary.isEmpty ? 1 : 0;
  final buckets = <int, SplayTreeSet<int>>{};
  var most = 0;
  for (final (i, b) in blocks.indexed) {
    if (b.items.length > keepOf(b)) {
      (buckets[b.items.length] ??= SplayTreeSet<int>()).add(i);
      if (b.items.length > most) most = b.items.length;
    }
  }
  while (running > budget && most > 0) {
    final bucket = buckets[most];
    if (bucket == null || bucket.isEmpty) {
      most--;
      continue;
    }
    final i = bucket.first;
    bucket.remove(i);
    final b = blocks[i];
    running -= b.removeLastItem();
    if (b.items.length > keepOf(b)) {
      (buckets[b.items.length] ??= SplayTreeSet<int>()).add(i);
    }
  }
  for (final cap in const [400, 200, 100]) {
    if (total() <= budget) break;
    for (final b in blocks) {
      if (b.summary.length <= cap) continue;
      // A summary whose first sentence is longer than the cap stays whole:
      // whole sessions are left out next instead, so a conference is never
      // emptied by the cut (Codex review round 59).
      final shorter = wholeSentences(b.summary, cap);
      if (shorter.isNotEmpty) b.summary = shorter;
    }
  }
  // A session thinned down to its title alone gives the model nothing to
  // write from: it is left out, not sent as a bare heading (Codex review
  // round 15).
  var leftOut = 0;
  bool empty(_Block b) => b.summary.isEmpty && b.items.isEmpty;
  leftOut += blocks.where(empty).length;
  blocks.removeWhere(empty);
  if (blocks.isEmpty) {
    return (lines: <String>[], sessionIds: <String>[], leftOut: leftOut);
  }
  // Every session still in the running, in conference order, so another
  // can be tried if the one kept cannot be cut to fit (round 63).
  final candidates = [...blocks];
  final leftOutBefore = leftOut;
  // A session too big to fit on its own goes first, so it cannot push out
  // sessions that would fit (Codex review round 17). One always stays.
  if (total() > budget) {
    final fitting = blocks.where((b) => b.tokens <= budget).length;
    if (fitting > 0) {
      leftOut += blocks.length - fitting;
      blocks.removeWhere((b) => b.tokens > budget);
    }
  }
  // Sessions go from the middle outwards; the kept opening and close are
  // chosen in one pass against a running total, not recounted per removal
  // (Codex review round 22).
  running = total();
  if (running > budget && blocks.length > 1) {
    final keep = List<bool>.filled(blocks.length, true);
    // What is left is always a prefix [0, a) and a suffix [b, n) around a
    // growing gap; removing the middle of what is left takes the element
    // on one edge of the gap.
    final n = blocks.length;
    var a = n;
    var b = n;
    while (running > budget && a + (n - b) > 1) {
      final mid = (a + (n - b)) ~/ 2;
      final i = mid < a ? mid : b + (mid - a);
      if (a == n) {
        // The first removal opens the gap.
        a = i;
        b = i + 1;
      } else if (i == a - 1) {
        a = i;
      } else {
        assert(i == b, 'the gap must stay contiguous');
        b = i + 1;
      }
      keep[i] = false;
      running -= blocks[i].tokens;
      leftOut++;
    }
    final kept = [
      for (var i = 0; i < blocks.length; i++)
        if (keep[i]) blocks[i],
    ];
    blocks
      ..clear()
      ..addAll(kept);
  }
  // One session still too big (a very long title, or a tiny context): cut
  // its title first, then its summary, until it fits. A session reduced to
  // its title alone gives the model nothing to write from, so then nothing
  // is returned and the writer refuses (Codex review round 8).
  // Cuts the lone session [b] to fit; false when nothing usable is left.
  bool shrinkAlone(_Block b) {
    while (total() > budget && b.header.length > 24) {
      b.header = '${b.header.substring(0, b.header.length * 2 ~/ 3)}…';
    }
    if (total() > budget && b.summary.isNotEmpty) {
      final full = b.summary;
      b.summary =
          _longestFitting(full, (candidate) {
            b.summary = candidate;
            return total() <= budget;
          }) ??
          '';
    }
    // A points-only session kept one point; if that point alone is too
    // long it is shortened too, never sent over budget (Codex review
    // round 21).
    void fitItems() {
      while (total() > budget && b.items.length > 1) {
        b.removeLastItem();
      }
      if (total() > budget && b.items.isNotEmpty) {
        final full = b.items.single;
        final best = _longestFitting(full, (candidate) {
          b.replaceLastItem(candidate);
          return total() <= budget;
        }, minLength: full.indexOf(': ') + 2);
        if (best == null) {
          b.removeLastItem();
        } else {
          b.replaceLastItem(best);
        }
      }
    }

    fitItems();
    // Nothing left: each of the session's points and follow-ups is tried
    // in turn, so one that fits is still written from (Codex review
    // rounds 62 and 65).
    if (empty(b)) {
      for (final item in b.originalItems) {
        b.addItem(item);
        fitItems();
        if (!empty(b)) break;
      }
    }
    return !empty(b);
  }

  if (blocks.length == 1) {
    // The kept session first, then the others in conference order: one
    // that cannot be cut to fit does not stop another that can (Codex
    // review round 63).
    final first = blocks.single;
    for (final b in [first, ...candidates.where((c) => c != first)]) {
      blocks
        ..clear()
        ..add(b);
      if (shrinkAlone(b)) {
        leftOut = leftOutBefore + candidates.length - 1;
        break;
      }
      blocks.clear();
    }
    if (blocks.isEmpty) {
      return (
        lines: <String>[],
        sessionIds: <String>[],
        leftOut: leftOutBefore + candidates.length,
      );
    }
  }
  return (
    lines: [for (final b in blocks) ...b.lines],
    sessionIds: [for (final b in blocks) b.activityId],
    leftOut: leftOut,
  );
}

String _oneLine(String text) => text.replaceAll(RegExp(r'\s+'), ' ').trim();

class _Block {
  _Block(this.activityId, this.code, this.header, this.summary, this.items)
    : originalItems = List.unmodifiable(items),
      _itemTokens = [for (final i in items) _lineTokens('$code $i')] {
    _itemTotal = _itemTokens.fold(0, (n, t) => n + t);
  }

  final String activityId;

  /// `[S1]` for the first session given, so every note names its session.
  final String code;
  String header;
  String summary;
  final List<String> items;

  /// The session's points and follow-ups as given, so one can stand in
  /// when nothing else of the session fits (Codex review rounds 62 and
  /// 65).
  final List<String> originalItems;
  final List<int> _itemTokens;
  late int _itemTotal;

  static int _lineTokens(String line) => estimateTokens(line) + 1;

  /// Removes the last point or follow-up and returns what it cost.
  int removeLastItem() {
    items.removeLast();
    final cost = _itemTokens.removeLast();
    _itemTotal -= cost;
    return cost;
  }

  /// Adds a point or follow-up at the end, keeping the cached cost right.
  void addItem(String item) {
    items.add(item);
    final cost = _lineTokens('$code $item');
    _itemTokens.add(cost);
    _itemTotal += cost;
  }

  /// Replaces the last point or follow-up, keeping the cached cost right.
  void replaceLastItem(String item) {
    items[items.length - 1] = item;
    final cost = _lineTokens('$code $item');
    _itemTotal += cost - _itemTokens.last;
    _itemTokens[_itemTokens.length - 1] = cost;
  }

  List<String> get lines => [
    '$code $header',
    if (summary.isNotEmpty) '$code SUMMARY: $summary',
    for (final item in items) '$code $item',
  ];

  int get tokens =>
      _lineTokens('$code $header') +
      (summary.isEmpty ? 0 : _lineTokens('$code SUMMARY: $summary')) +
      _itemTotal;
}

final _separator = RegExp(r'^\s*(-{3,}|\*{3,}|_{3,})\s*$');

// The cleaner removes only a short, fixed set of phrasings that announce
// or offer to revise the draft. Anything looser kept catching real writing
// (Codex review rounds 10 to 12), and a stray assistant line the user can
// delete costs less than a lost hook or call to action.

/// "Okay, here's a LinkedIn post drafted from the notes:", "Sure, here's
/// the briefing:", "Below is a draft:". The draft word must follow "here's"
/// and an article directly (up to three words between), so "Here's what
/// the briefing taught me:" stays.
final _opening = RegExp(
  r"^\s*((okay|ok|sure|certainly|of course)\b[,!.]?\s*)?(here'?s|here is|below is) (a|an|the|your|my) ([\w-]+ ){0,3}(draft|post|briefing|outline|blog|article|version|write-?up)\b[^:]{0,60}:\s*$",
  caseSensitive: false,
);

/// A revising verb aimed at the draft itself: "shorten it", "change the
/// tone", "make it more formal". "Should I change how I measure customer
/// retention?" names no draft (round 19); "make" and "change" count only
/// with a style word or a draft noun, so "make this a priority" stays
/// (round 20).
///
/// Round 49: each offer must end the line, after at most "further" or an
/// audience, so "tailor this training for your team?" stays as writing.
const _reviseEnd =
    r'( (further|more|a bit|a little|slightly))?'
    r'( for (a|an|the|your) ([\w-]+ ){0,3}(audience|readers|readership))?'
    r'[.!?]*\s*$';
const _reviseDraft =
    r'((refine|revise|shorten|lengthen|rewrite|reword|tweak|tailor|polish) '
    r'(it|this|that)'
    '$_reviseEnd'
    r'|(refine|revise|adjust|shorten|lengthen|expand|rewrite|reword|change|'
    r'edit|tweak|tailor|polish) the (draft|post|briefing|outline|blog|'
    r'article|text|wording|tone|piece|version)'
    '$_reviseEnd'
    // Round 47: only a whole style change, ending the line, so "make it
    // more accessible for your team?" stays as a question to readers.
    r'|make (it|this|that) ((a (bit|little) )?(shorter|longer|punchier|'
    r'simpler|snappier|clearer|tighter)|(a (bit|little) )?(more|less) '
    r'(formal|informal|casual|concise|detailed|technical|professional|'
    r'engaging|conversational|personal|punchy|friendly))[.!?]*\s*$)';

/// Whole offers to revise the draft, phrased as an assistant speaks to its
/// user. "Let me know if these changes have affected your team." and
/// "Let me know if you want to collaborate on these ideas." stay.
final _closings = [
  RegExp(
    r'^\s*(let me know|feel free to let me know|just let me know) if '
    // Round 50: only the whole offer, so "... any changes to the proposed
    // roadmap before Friday." stays as a call to action.
    r"(you('d| would) like any (changes|edits|adjustments|tweaks|revisions)"
    r'( (to|in) (it|this|that|the (draft|post|briefing|outline|blog|article|'
    r'text|wording|tone|piece|version)))?[.!?]*\s*$'
    r"|you('d| would) like me to "
    '$_reviseDraft'
    r'|you want me to '
    '$_reviseDraft'
    // Only the whole offer: "... anything else your team learned" is a
    // question to readers and stays (Codex review round 24).
    r"|there'?s anything else( (i can (help with|do)|you('d| would) like "
    r'(me to change|changed)))?[.!?]*\s*$)',
    caseSensitive: false,
  ),
  RegExp(
    r'^\s*(would you like|do you want) me to '
    '$_reviseDraft',
    caseSensitive: false,
  ),
  // No "Shall I / Should I ..." pattern: posts are written in the first
  // person, so such a question is as likely the writing as an offer.
  RegExp(
    r'^\s*feel free to (adjust|edit|change|tweak|modify) (the|this) '
    r'(draft|post|briefing|outline|blog|article|tone|wording|text)'
    r'( (as (needed|you see fit|you like)|to suit (you|your (audience|'
    r'style|voice))))?[.!]*\s*$',
    caseSensitive: false,
  ),
  RegExp(r'^\s*i hope this (helps|works)[.!]*\s*$', caseSensitive: false),
];
bool _isClosing(String line) =>
    line.length <= 160 && _closings.any((r) => r.hasMatch(line));
final _placeholder = RegExp(
  r'^\s*[-–—]*\s*\[(your name|name)\]\s*$',
  caseSensitive: false,
);

/// Removes what small models add around the writing (P3-03): an opening
/// "Okay, here's a draft:" line, separator lines at either end, a
/// "[Your Name]" line and a closing offer such as "Let me know if you'd
/// like changes". The writing itself is not changed.
String cleanWritingAnswer(String answer) {
  final lines = answer.trim().split('\n');
  bool edge(String l) => l.trim().isEmpty || _separator.hasMatch(l);
  void trimEnds() {
    while (lines.isNotEmpty && edge(lines.first)) {
      lines.removeAt(0);
    }
    while (lines.isNotEmpty && edge(lines.last)) {
      lines.removeLast();
    }
  }

  trimEnds();
  // Even a lone opening or closing line goes: an answer that is nothing but
  // boilerplate becomes empty, and the writer keeps the old draft.
  if (lines.isNotEmpty && _opening.hasMatch(lines.first)) {
    lines.removeAt(0);
    trimEnds();
  }
  while (lines.isNotEmpty &&
      (_isClosing(lines.last) || _placeholder.hasMatch(lines.last))) {
    lines.removeLast();
    trimEnds();
  }
  lines.removeWhere(_placeholder.hasMatch);
  trimEnds();
  // A removed line in the middle leaves two blank lines; keep one.
  return lines
      .join('\n')
      .replaceAll(RegExp(r'\n[ \t]*\n(?:[ \t]*\n)+'), '\n\n');
}
