import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/theme/tokens.dart';
import '../../data/repositories/repository_providers.dart';
import '../../domain/ai/conference_writing.dart';
import '../../domain/ai/text_generation_engine.dart';
import '../../domain/services/conference_writer.dart';
import '../summaries/summary_providers.dart';
import 'writing_providers.dart';

/// Write up a conference (P3-03): a briefing note, LinkedIn post,
/// presentation outline or blog draft, written on this device from the
/// session summaries. The draft is editable and copied by the user; the app
/// never publishes anything.
class ConferenceWritingScreen extends ConsumerStatefulWidget {
  const ConferenceWritingScreen({super.key, required this.conferenceId});

  final String conferenceId;

  @override
  ConsumerState<ConferenceWritingScreen> createState() =>
      _ConferenceWritingScreenState();
}

class _ConferenceWritingScreenState
    extends ConsumerState<ConferenceWritingScreen> {
  static const _recordingMessage =
      'A recording is running. Writing waits until it stops, so the '
      'recording keeps the processor.';

  bool _loading = true;
  bool _loadFailed = false;
  WritingMaterial? _material;

  /// [writingSourcesFingerprint] of [_material], computed once when it
  /// loads, not on every rebuild while typing (Codex review round 24).
  /// Keyed by [WritingKind.allowsPrivate]: the briefing is written from
  /// more sessions than the public kinds.
  Map<bool, String> _materialFingerprints = const {};

  /// Unsaved text per kind, kept when switching kinds so edits are not lost.
  final _unsaved = <WritingKind, String>{};

  /// True while a written draft is being saved; Stop is hidden then, as the
  /// file replacement cannot be undone halfway.
  bool _committing = false;

  /// True until the current kind's saved draft has been looked up; Write
  /// waits, so an existing draft is never replaced without the warning.
  bool _draftLoading = false;
  int _draftLoad = 0;
  String? _unavailable;
  WritingKind _kind = WritingKind.briefing;
  WritingDraft? _draft;
  bool _draftUnreadable = false;
  final _text = TextEditingController();

  /// Changes whenever the editor's text is replaced, not typed, so the
  /// editor is rebuilt with no undo history: undo can never bring back
  /// another draft's text under this draft's sources (Codex review round
  /// 61).
  var _editorGeneration = 0;

  void _replaceText(String text) {
    _text.text = text;
    _editorGeneration++;
  }

  bool _dirty = false;

  ConferenceWriter? _writer;

  /// The model being opened and checked. A Stop then Write while it is
  /// checked waits for the same check instead of starting another (Codex
  /// review round 45, as in the Summary tab).
  Future<TextGenerationEngine>? _opening;
  bool _running = false;

  /// True while edits are being saved; switching kind waits for it.
  bool _saving = false;
  int _run = 0;
  double? _progress;
  String? _error;

  @override
  void initState() {
    super.initState();
    // Every change rebuilds: Save and Copy depend on the text itself, not
    // only on whether it differs from the draft.
    _text.addListener(() {
      if (!mounted) return;
      setState(() => _dirty = _draft != null && _text.text != _draft!.text);
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    // Leaving stops writing in progress; nothing is saved.
    unawaited(_writer?.cancel());
    _text.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_loadFailed) {
      setState(() {
        _loadFailed = false;
        _loading = true;
      });
    }
    WritingMaterial? material;
    String? unavailable;
    try {
      material = await ref.read(writingMaterialProvider)(widget.conferenceId);
      // Reading every summary can take a while; the screen may be gone.
      if (!mounted) return;
      // A failed model check only stops new writing; saved drafts stay
      // readable and editable (Codex review round 9).
      try {
        unavailable = await ref
            .read(summaryModelAccessProvider)
            .unavailableReason();
      } on Object {
        unavailable =
            'The AI model could not be checked, so writing is off for now. '
            'Saved drafts can still be read, edited and copied.';
      }
    } on Object {
      if (mounted) {
        setState(() {
          _loading = false;
          _loadFailed = true;
        });
      }
      return;
    }
    if (!mounted) return;
    setState(() {
      _material = material;
      _materialFingerprints = material == null
          ? const {}
          : {
              for (final allows in [false, true])
                allows: writingSourcesFingerprint(
                  material.sourcesFor(
                    allows ? WritingKind.briefing : WritingKind.linkedin,
                  ),
                  context: material.context,
                ),
            };
      _unavailable = unavailable;
      _loading = false;
      _draftLoading = true;
    });
    await _loadDraft();
  }

  Future<void> _loadDraft() async {
    final kind = _kind;
    // Only the newest lookup may fill the editor: switching A, B, A quickly
    // leaves two lookups for A in flight.
    final load = ++_draftLoad;
    if (!_draftLoading) setState(() => _draftLoading = true);
    WritingDraft? draft;
    var unreadable = false;
    try {
      draft = await (await ref.read(
        writingStoreProvider,
      )()).load(widget.conferenceId, kind);
    } on Object {
      unreadable = true;
    }
    if (!mounted || load != _draftLoad) return;
    setState(() {
      _draftLoading = false;
      _draft = draft;
      _draftUnreadable = unreadable;
      // Edits made before switching away come back, still unsaved. If the
      // saved draft cannot be read, or is gone, they stay cached, not
      // dropped, until it loads again or a new draft is written; leaving
      // still asks first (Codex review round 17).
      _replaceText(
        unreadable || draft == null ? '' : _unsaved.remove(kind) ?? draft.text,
      );
      // Restoring text equal to what the field already held (a cleared
      // draft comes back as '') fires no listener, so dirtiness is set here
      // (Codex review round 22).
      _dirty = draft != null && !unreadable && _text.text != draft.text;
    });
  }

  void _choose(WritingKind kind) {
    if (_running || _saving || kind == _kind) return;
    if (_dirty) _unsaved[_kind] = _text.text;
    setState(() {
      _kind = kind;
      _draft = null;
      _error = null;
      _replaceText('');
      // Clearing an already empty field fires no listener; nothing shown
      // now is an edit (Codex review round 23).
      _dirty = false;
    });
    unawaited(_loadDraft());
  }

  bool _recording() => ref.read(summaryBlockedByRecordingProvider)();

  Future<void> _write() async {
    final material = _material;
    if (material == null || material.sourcesFor(_kind).isEmpty || _running) {
      return;
    }
    if (_recording()) {
      setState(() => _error = _recordingMessage);
      return;
    }
    final kind = _kind;
    final run = ++_run;
    bool current() => mounted && run == _run;
    setState(() {
      _running = true;
      _error = null;
      _progress = null;
    });
    TextGenerationEngine? engine;
    try {
      // Inside the guard, so a model that fails as it is asked, not only
      // later, still resets the screen (Codex review round 51).
      final opening = _opening ??= ref.read(summaryModelAccessProvider).open();
      try {
        engine = await opening;
      } finally {
        if (identical(_opening, opening)) _opening = null;
      }
      if (!current()) {
        // Stopped while the model was checked. A newer run waiting on the
        // same check owns the engine; otherwise nothing will use it.
        if (mounted && _running) engine = null;
        return;
      }
      // Loading can take long enough for a recording to start.
      if (_recording()) {
        _fail(_recordingMessage);
        return;
      }
      final writer = ConferenceWriter(engine: engine, blocked: _recording);
      setState(() => _writer = writer);
      final draft = await writer.write(
        kind,
        conferenceId: widget.conferenceId,
        context: material.context,
        sources: material.sourcesFor(kind),
        onProgress: (p) {
          // A stopped run's late callbacks must not move the new run's bar.
          if (current()) setState(() => _progress = p);
        },
      );
      if (!current()) return;
      // The conference may have been deleted meanwhile.
      if (await ref
              .read(conferenceRepositoryProvider)
              .get(widget.conferenceId) ==
          null) {
        return;
      }
      final store = await ref.read(writingStoreProvider)();
      // Stop pressed after the model answered still means nothing is saved.
      if (!current()) return;
      // From here the file is replaced; Stop is hidden until it is done.
      setState(() => _committing = true);
      try {
        await store.save(draft);
      } finally {
        if (mounted) setState(() => _committing = false);
      }
      if (!mounted || kind != _kind) return;
      _unsaved.remove(kind);
      setState(() {
        _draft = draft;
        _draftUnreadable = false;
        _replaceText(draft.text);
        _dirty = false;
      });
    } on TextGenerationCancelledException {
      // Stopped by the user or by leaving; the old draft stays.
    } on WritingBlockedByRecordingException {
      if (current()) _fail(_recordingMessage);
    } on Object {
      if (current()) {
        _fail(
          'The draft could not be written. Your session summaries are '
          'unchanged. Try again.',
        );
      }
    } finally {
      unawaited(engine?.dispose());
      if (current()) {
        setState(() {
          _writer = null;
          _running = false;
        });
      }
    }
  }

  /// Drops the run at once, whatever stage it is in: loading the model,
  /// writing, or about to save. Its result is discarded and the old draft
  /// stays.
  void _stop() {
    final writer = _writer;
    if (writer != null) unawaited(writer.cancel());
    setState(() {
      _run++;
      _writer = null;
      _running = false;
      _progress = null;
    });
  }

  /// The route stays mounted while its exit animation runs, so leaving
  /// drops the run at once rather than waiting for dispose: a model answer
  /// arriving meanwhile is not saved (Codex review round 9). A save already
  /// under way is left to finish.
  void _abandonRun() {
    if (_committing) return;
    _run++;
    final writer = _writer;
    if (writer != null) unawaited(writer.cancel());
  }

  void _fail(String message) {
    if (mounted) setState(() => _error = message);
  }

  Future<void> _saveEdits() async {
    final draft = _draft;
    if (draft == null || _saving || _text.text.trim().isEmpty) return;
    final edited = draft.withText(_text.text);
    setState(() => _saving = true);
    try {
      await (await ref.read(writingStoreProvider)()).save(edited);
    } on Object {
      if (mounted) setState(() => _saving = false);
      _fail('Your changes could not be saved. Copy them before leaving.');
      return;
    }
    if (!mounted) return;
    // Only this draft's state changes; text typed during the save stays
    // marked as unsaved.
    if (!identical(_draft, draft)) {
      setState(() => _saving = false);
      return;
    }
    setState(() {
      _saving = false;
      _draft = edited;
      _dirty = _text.text != edited.text;
      _error = null;
    });
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(const SnackBar(content: Text('Changes saved')));
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: _text.text));
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(content: Text('Copied. Check it before you share it.')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodyMedium?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final scaffold = Scaffold(
      appBar: AppBar(title: const Text('Write up')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _loadFailed
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(TokenSpace.space4),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text(
                      'The session summaries could not be read.',
                      key: Key('writing-load-failed'),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: TokenSpace.space3),
                    OutlinedButton(
                      key: const Key('writing-retry'),
                      onPressed: _load,
                      child: const Text('Try again'),
                    ),
                  ],
                ),
              ),
            )
          : _material == null
          ? const Center(child: Text('Conference not found'))
          : SingleChildScrollView(
              padding: const EdgeInsets.all(TokenSpace.space4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'Turn your session summaries into a draft to check, edit '
                    'and share yourself. It is written on this device; nothing '
                    'is sent anywhere or posted for you.',
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: TokenSpace.space4),
                  Wrap(
                    spacing: TokenSpace.space2,
                    runSpacing: TokenSpace.space2,
                    children: [
                      for (final kind in WritingKind.values)
                        ChoiceChip(
                          key: Key('writing-kind-${kind.key}'),
                          label: Text(kind.label),
                          selected: kind == _kind,
                          onSelected: _running || _saving
                              ? null
                              : (_) => _choose(kind),
                        ),
                    ],
                  ),
                  const SizedBox(height: TokenSpace.space4),
                  ..._sourceRows(muted),
                  if (_running) ..._progressRows(theme),
                  if (_error case final error?) ...[
                    Text(
                      error,
                      key: const Key('writing-error'),
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                    const SizedBox(height: TokenSpace.space3),
                  ],
                  ..._actionRows(theme),
                  if (_draft != null) ..._draftRows(theme, muted, _draft!),
                ],
              ),
            ),
    );
    // Leaving with unsaved edits, here or cached for another kind, asks
    // first instead of losing them silently (Codex review round 8).
    return PopScope(
      // While a save runs, Back waits: offering "Discard" then could not
      // stop the edits being written (Codex review round 10).
      // The same holds while a new draft replaces the old file: leaving and
      // reopening then could load the old draft (Codex review round 13).
      canPop: !_saving && !_committing && !_hasUnsavedEdits,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          _abandonRun();
        } else if (!_saving && !_committing) {
          unawaited(_confirmLeave());
        }
      },
      child: scaffold,
    );
  }

  bool get _hasUnsavedEdits => _dirty || _unsaved.isNotEmpty;

  Future<void> _confirmLeave() async {
    // Back stops writing in progress before asking, as leaving does: a draft
    // finishing behind the dialog could otherwise replace the edits the user
    // then chooses to keep (Codex review round 14).
    if (_running && !_committing) _stop();
    final leave = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Leave without saving?'),
        content: const Text(
          'Your changes to the write-up have not been saved. Leaving '
          'discards them.',
        ),
        actions: [
          TextButton(
            key: const Key('writing-leave-stay'),
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Stay'),
          ),
          TextButton(
            key: const Key('writing-leave-discard'),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Discard and leave'),
          ),
        ],
      ),
    );
    if (leave != true || !mounted || _saving || _committing) return;
    setState(() {
      _unsaved.clear();
      _dirty = false;
    });
    Navigator.of(context).pop();
  }

  List<Widget> _sourceRows(TextStyle? muted) {
    final m = _material!;
    final sources = m.sourcesFor(_kind);
    final n = sources.length;
    final privateUsed = sources.where((s) => s.isPrivate).length;
    final notesUsed = sources
        .where((s) => m.privateNoteIds.contains(s.activityId))
        .length;
    final without = m.withoutSummaryFor(_kind);
    final unreadable = m.unreadableFor(_kind);
    final notes = <String>[
      if (without > 0)
        '$without ${without == 1 ? 'session has' : 'sessions have'} '
            'no summary yet. Make one on the session\'s Summary tab to '
            'include it.',
      if (!_kind.allowsPrivate && m.privateNoteIds.isNotEmpty)
        '${m.privateNoteIds.length} '
            '${m.privateNoteIds.length == 1 ? 'session is' : 'sessions are'} '
            'left out because ${m.privateNoteIds.length == 1 ? 'its summary' : 'their summaries'} '
            'may include private thoughts. Only the briefing uses '
            '${m.privateNoteIds.length == 1 ? 'it' : 'them'}.',
      if (!_kind.allowsPrivate && m.privateLeftOut > 0)
        '${m.privateLeftOut} private '
            '${m.privateLeftOut == 1 ? 'session is' : 'sessions are'} left '
            'out.',
      if (m.outOfDateIds.isNotEmpty)
        '${m.outOfDateIds.length} '
            '${m.outOfDateIds.length == 1 ? 'summary is' : 'summaries are'} '
            'out of date because the session changed after '
            '${m.outOfDateIds.length == 1 ? 'it was' : 'they were'} made, so '
            '${m.outOfDateIds.length == 1 ? 'it is' : 'they are'} left out. '
            'Make ${m.outOfDateIds.length == 1 ? 'it' : 'them'} again on the '
            'session\'s Summary tab to include '
            '${m.outOfDateIds.length == 1 ? 'it' : 'them'}.',
      if (unreadable > 0)
        '$unreadable ${unreadable == 1 ? 'summary' : 'summaries'} '
            'could not be read and ${unreadable == 1 ? 'is' : 'are'} left '
            'out.',
    ];
    return [
      Text(
        n == 0
            ? m.sources.isEmpty &&
                      m.privateSources.isEmpty &&
                      m.unreadable == 0 &&
                      m.privateUnreadable == 0 &&
                      m.outOfDateIds.isEmpty
                  ? 'No session in this conference has a summary yet.'
                  // Summaries exist but none can be used for this kind
                  // (Codex review round 30); the notes below say why.
                  : 'No session summary can be used for a '
                        '${_kind.label.toLowerCase()}.'
            : 'Uses the summaries of $n ${n == 1 ? 'session' : 'sessions'}.',
        key: const Key('writing-sources'),
      ),
      if (privateUsed > 0)
        Text(
          [
            if (privateUsed > notesUsed)
              'Includes ${privateUsed - notesUsed} private '
                  '${privateUsed - notesUsed == 1 ? 'session' : 'sessions'}.',
            if (notesUsed > 0)
              'Includes private thoughts from $notesUsed '
                  '${notesUsed == 1 ? 'session' : 'sessions'}.',
            'Keep this briefing internal.',
          ].join(' '),
          key: const Key('writing-private-included'),
        ),
      for (final note in notes) Text(note, style: muted),
      const SizedBox(height: TokenSpace.space3),
    ];
  }

  List<Widget> _progressRows(ThemeData theme) => [
    LinearProgressIndicator(
      key: const Key('writing-progress'),
      value: _progress,
      semanticsLabel: 'Writing',
    ),
    const SizedBox(height: TokenSpace.space2),
    Text(
      _writer == null
          ? 'Loading the AI model. This can take a minute.'
          : 'Writing on this device. On a phone this can take a few '
                'minutes; stay on this screen.',
      style: theme.textTheme.bodyMedium,
    ),
    if (!_committing)
      Align(
        alignment: AlignmentDirectional.centerStart,
        child: TextButton(
          key: const Key('writing-stop'),
          onPressed: _stop,
          child: const Text('Stop'),
        ),
      ),
    const SizedBox(height: TokenSpace.space3),
  ];

  List<Widget> _actionRows(ThemeData theme) {
    if (_running) return const [];
    final canWrite =
        _unavailable == null && _material!.sourcesFor(_kind).isNotEmpty;
    // A saved draft that cannot be read is reported whether or not writing
    // is available (Codex review round 11).
    final unreadable = [
      if (!_draftUnreadable &&
          !_draftLoading &&
          _draft == null &&
          _unsaved.containsKey(_kind))
        Padding(
          padding: const EdgeInsets.only(bottom: TokenSpace.space2),
          child: Text(
            'The saved draft is no longer there. Your unsaved changes to it '
            'are kept and come back if it returns. Leaving asks before '
            'discarding them.',
            key: const Key('writing-draft-gone'),
            style: theme.textTheme.bodyMedium,
          ),
        ),
      if (_draftUnreadable)
        Padding(
          padding: const EdgeInsets.only(bottom: TokenSpace.space2),
          child: Text(
            [
              'The saved draft could not be read.',
              if (_unsaved.containsKey(_kind))
                'Your unsaved changes are kept and come back when it can be '
                    'read.',
              if (canWrite)
                _unsaved.containsKey(_kind)
                    ? 'Writing a new one replaces both.'
                    : 'Writing a new one replaces it.',
            ].join(' '),
            key: const Key('writing-unreadable'),
            style: theme.textTheme.bodyMedium,
          ),
        ),
    ];
    if (_unavailable case final reason?) {
      return [
        ...unreadable,
        Text(
          reason,
          key: const Key('writing-unavailable'),
          style: theme.textTheme.bodyMedium,
        ),
      ];
    }
    if (!canWrite) return unreadable;
    return [
      ...unreadable,
      Align(
        alignment: AlignmentDirectional.centerStart,
        child: FilledButton.icon(
          key: const Key('writing-create'),
          onPressed: _saving || _draftLoading ? null : _write,
          icon: const Icon(Icons.auto_awesome_outlined),
          label: Text(
            _draft == null
                ? 'Write ${_kind.label.toLowerCase()}'
                : 'Write again',
          ),
        ),
      ),
      if (_draft != null || _unsaved.containsKey(_kind))
        Padding(
          padding: const EdgeInsets.only(top: TokenSpace.space1),
          child: Text(
            _draft != null
                ? 'Writing again replaces this draft, including your changes.'
                // Cached edits to a draft that has gone are discarded by a
                // new draft too (Codex review round 18).
                : 'Writing replaces your unsaved changes to the old draft.',
            key: const Key('writing-replace-warning'),
            style: theme.textTheme.bodySmall,
          ),
        ),
      const SizedBox(height: TokenSpace.space4),
    ];
  }

  List<Widget> _draftRows(ThemeData theme, TextStyle? muted, WritingDraft d) {
    final stale =
        d.sourcesFingerprint != _materialFingerprints[_kind.allowsPrivate];
    // Every session this draft used must still exist and, except for the
    // briefing, not be private; otherwise it stays hidden until written
    // again (P3-03).
    final allowed = _material!.allowedIdsFor(_kind);
    final privateIds = _material!.privateIds;
    // What the draft recorded counts too: its text keeps private words even
    // after the session's private notes are removed and its summary made
    // again; a draft from before the record counts as private (Codex
    // review round 30, as in exports).
    final usesPrivate =
        d.sessionIds.any(privateIds.contains) || d.mayUsePrivate;
    final hidden =
        d.sessionIds.any((id) => !allowed.contains(id)) ||
        (usesPrivate && !_kind.allowsPrivate);
    if (hidden) {
      // The text is withheld, not only the Copy button: an editor would
      // still let it be selected and copied.
      return [
        Text(
          _kind.allowsPrivate
              ? 'This draft uses a session that was deleted, so it is '
                    'hidden. Write again to leave that session out.'
              : 'This draft uses a private session, private thoughts, or '
                    'a session that was deleted, so it is hidden. Write '
                    'again to leave them out.',
          key: const Key('writing-private'),
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.error,
          ),
        ),
      ];
    }
    final locked = _running || _saving;
    return [
      Text(
        'Machine-generated by ${d.modelId}${d.edited ? ', edited by you' : ''}. '
        'It may be wrong; check it against your sessions before sharing.',
        key: const Key('writing-label'),
        style: muted,
      ),
      if (_material!.draftMayBeOutdated(d))
        Text(
          'A session this draft used has changed since, for example speech '
          'was cut. The draft may still include it. Check it, or make the '
          'summary again and write again. It is left out of exports until '
          'then.',
          key: const Key('writing-out-of-date'),
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.error,
          ),
        ),
      if (usesPrivate)
        Text(
          'Uses private sessions. Keep it internal and do not post it.',
          key: const Key('writing-draft-private'),
          style: theme.textTheme.bodyMedium,
        ),
      if (isSmallWritingModel(d.modelId))
        Text(
          'Written by the small model, which can credit a point to the '
          'wrong session or add things that were not said. Check every '
          'point.',
          key: const Key('writing-small-model'),
          style: muted,
        ),
      if (stale)
        Text(
          'Session summaries or the conference details changed after this '
          'was written. Write again to include the changes.',
          key: const Key('writing-stale'),
          style: muted,
        ),
      if (d.sessionsLeftOut > 0)
        Text(
          '${d.sessionsLeftOut} ${d.sessionsLeftOut == 1 ? 'session' : 'sessions'} '
          'did not fit the AI model and ${d.sessionsLeftOut == 1 ? 'was' : 'were'} '
          'left out.',
          key: const Key('writing-left-out'),
          style: muted,
        ),
      const SizedBox(height: TokenSpace.space3),
      KeyedSubtree(
        key: ValueKey(_editorGeneration),
        child: TextField(
          key: const Key('writing-text'),
          controller: _text,
          // No editing while a new draft is written over this one.
          enabled: !_running,
          maxLines: null,
          minLines: 8,
          keyboardType: TextInputType.multiline,
          decoration: InputDecoration(
            labelText: _kind.label,
            border: const OutlineInputBorder(),
          ),
        ),
      ),
      const SizedBox(height: TokenSpace.space3),
      Wrap(
        spacing: TokenSpace.space2,
        runSpacing: TokenSpace.space2,
        children: [
          OutlinedButton.icon(
            key: const Key('writing-copy'),
            onPressed: locked || _text.text.trim().isEmpty ? null : _copy,
            icon: const Icon(Icons.copy_outlined),
            label: const Text('Copy'),
          ),
          OutlinedButton.icon(
            key: const Key('writing-save'),
            onPressed: _dirty && !locked && _text.text.trim().isNotEmpty
                ? _saveEdits
                : null,
            icon: const Icon(Icons.save_outlined),
            label: const Text('Save changes'),
          ),
        ],
      ),
    ];
  }
}
