import 'package:festapp_core/formatting.dart';
import 'package:festapp_core/time.dart';
import 'package:fstapp/services/dialog_helper.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'cancellation_api.dart';
import 'cancellation_policy_model.dart';
import 'cancellation_strings.dart';

part 'cancellation_policy_sections.dart';
part 'cancellation_policy_context.dart';
part 'cancellation_policy_backfill.dart';
part 'cancellation_policy_rates.dart';
part 'cancellation_policy_simulation.dart';

class CancellationPolicyEditor extends StatefulWidget {
  const CancellationPolicyEditor({
    super.key,
    required this.unit,
    this.occasion,
    this.form,
    this.api,
    this.onOpenForm,
    this.onOpenOrganizer,
    this.onBackfillChanged,
  }) : assert(unit != null || occasion != null),
       assert(form == null || occasion != null);
  final int? unit;
  final int? occasion;
  final int? form;
  final CancellationApi? api;

  /// A hosting dialog can provide the backfill title and shrink to the task.
  final ValueChanged<bool>? onBackfillChanged;
  final Future<void> Function(CancellationData form)? onOpenForm;
  final Future<void> Function(int unit)? onOpenOrganizer;
  @override
  CancellationPolicyEditorState createState() =>
      CancellationPolicyEditorState();
}

enum _Page {
  overview,
  backfill,
  details,
  rates,
  reasons,
  scope,
  finance,
  preview,
  simulation,
  compare,
}

class CancellationPolicyEditorState extends State<CancellationPolicyEditor> {
  late final _api = widget.api ?? CancellationApi(Supabase.instance.client);
  final _scroll = ScrollController();
  CancellationData? _data, _remote, _impact, _candidate;
  List<CancellationData> _forms = [], _profiles = [], _scheduled = [];
  late PolicyDraft _draft;
  PolicyDraft? _effective, _published, _ownDraft;
  DateTime? _effectiveSince;
  late DateTime _date;
  int? _scheduledIndex;
  String _profile = newPolicyProfile, _search = '';
  String? _notice, _error;
  bool _busy = false, _dirty = false, _showDraft = false, _accepted = false;
  bool _conflict = false, _asking = false;
  _Page _page = _Page.overview;
  PolicyBand? _selectedBand;
  int? _dragDayLimit;
  PolicyBand? _splitting;
  String _split = '';
  _Scenario? _scenario;
  late _Backfill _backfill;
  final _form = GlobalKey<FormState>();
  int _selection = 0;
  ({
    CancellationData rules,
    DateTime date,
    bool dirty,
    bool showDraft,
    int? scheduled,
  })?
  _beforeEdit;

  String t(String key) => CancellationStrings.text(context, key);
  bool get _contextual => widget.occasion != null;
  int get _unit => _contextual ? _data!['unit'] as int : widget.unit!;
  String get _locale => Localizations.localeOf(context).toLanguageTag();
  bool get _hasStoredProfile =>
      _published != null || _data?['draftRules'] != null;
  String get _displayName =>
      (_data?['displayName'] as String?) ?? _shown.value('name');
  bool get _hasDraft => _dirty || _data?['draftRules'] != null;
  bool get _empty =>
      _published == null &&
      _effective == null &&
      !_hasDraft &&
      _scheduled.isEmpty;
  bool get _reviewing => _page == _Page.preview || _page == _Page.compare;
  bool get _conflicting =>
      policyRows(_impact?['assignments']).any((a) => a['conflict'] == true);
  PolicyDraft get _shown => _showDraft
      ? _draft
      : _scheduledIndex != null
      ? PolicyDraft(
          CancellationData.from(_scheduled[_scheduledIndex!]['rules'] as Map),
        )
      : _effective ?? _published ?? _draft;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _update(VoidCallback change) => setState(change);
  void _change(VoidCallback change) => setState(() {
    change();
    _dirty = true;
    _notice = null;
    _error = null;
  });

  void _go(_Page page, {String? error, String? notice}) {
    if ((_page == _Page.backfill) != (page == _Page.backfill)) {
      widget.onBackfillChanged?.call(page == _Page.backfill);
    }
    FocusScope.of(context).unfocus();
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() {
      _page = page;
      _notice = notice;
      _error = error;
      _search = '';
      _selectedBand = null;
      _dragDayLimit = null;
      _splitting = null;
    });
  }

  void _read(CancellationData data, {bool draft = false}) {
    PolicyDraft? read(dynamic raw) =>
        raw is Map ? PolicyDraft(CancellationData.from(raw)) : null;
    _beforeEdit = null;
    _data = data;
    _ownDraft = null;
    _profile = _contextual
        ? data['profile'] as String
        : data['profile'] as String? ?? newPolicyProfile;
    _forms = policyRows(data['forms']);
    _profiles = policyRows(data['profiles']);
    _scheduled = policyRows(data['scheduled']);
    _published = read(data['rules']);
    _effective = _contextual
        ? _contextBase(data)
        : read(data['effectiveRules']);
    _effectiveSince = DateTime.tryParse('${data['effectiveSince']}');
    _draft =
        read(data['draftRules'] ?? data['rules'] ?? data['effectiveRules']) ??
        (_contextual ? _contextBase(data) : PolicyDraft({}));
    _date =
        DateTime.tryParse('${data['draftEffectiveAt']}') ??
        (_scheduled.isNotEmpty
            ? DateTime.tryParse('${data['effectiveAt']}')
            : null) ??
        DateTime.now().toUtc();
    _dirty = _conflict = false;
    _remote = _impact = _candidate = null;
    _showDraft =
        draft ||
        _effective == null && _scheduled.isEmpty && data['draftRules'] != null;
    _scheduledIndex = !_showDraft && _effective == null && _scheduled.isNotEmpty
        ? 0
        : null;
  }

  Future<void> _run(Future<void> Function() task, String failure) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = _notice = null;
    });
    try {
      await task();
    } catch (error) {
      if (!mounted) return;
      final message = error is PostgrestException ? error.message : '';
      if (_page == _Page.backfill) {
        if (_scroll.hasClients) _scroll.jumpTo(0);
        _backfill.preview = null;
        _backfill.stalePolicy = message.contains('CANCELLATION_POLICY_CHANGED');
        _error = _backfill.stalePolicy
            ? 'backfillPolicyChanged'
            : message.contains('CANCELLATION_BACKFILL_CHANGED')
            ? 'backfillChanged'
            : failure;
        return;
      }
      _conflict |= message.contains('CANCELLATION_POLICY_CHANGED');
      _error = switch (message) {
        'CANCELLATION_ASSIGNMENT_CONFLICT' => 'conflictRefresh',
        'CANCELLATION_SCOPE_INVALID' => 'selectForm',
        'CANCELLATION_BANDS_OVERLAP' => 'overlap',
        'CANCELLATION_REASON_INVALID' => 'duplicateReason',
        _ => _conflict ? 'concurrent' : failure,
      };
      if (_page == _Page.preview) _go(_Page.overview, error: _error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<CancellationData> _fetch({String? profile}) => _contextual
      ? _api.policyContext(widget.unit, widget.occasion!, form: widget.form)
      : _api.policy(_unit, profile: profile);

  Future<void> _load({String? profile, bool compare = false}) => _run(() async {
    final result = await _fetch(profile: profile);
    if (!mounted) return;
    if (compare) {
      _remote = result;
      _go(_Page.compare);
    } else {
      _read(result);
      _go(_Page.overview);
    }
  }, 'loadError');

  Future<void> _rename() async {
    final current = _displayName;
    final name = await DialogHelper.showInputDialog(
      context: context,
      initialValue: current,
      dialogTitle: t('renamePolicy'),
      labelText: t('name'),
    );
    if (!mounted || name == null || name == current || _dirty) return;
    if (name.isEmpty || name.runes.length > 120) {
      setState(() => _error = 'policyNameInvalid');
      return;
    }
    await _run(() async {
      await _api.renamePolicy(_unit, _profile, name);
      final result = await _fetch(profile: _profile);
      if (!mounted) return;
      final wasShowingDraft = _showDraft;
      final scheduledIndex = _scheduledIndex;
      _read(result, draft: wasShowingDraft);
      if (scheduledIndex != null && scheduledIndex < _scheduled.length) {
        _scheduledIndex = scheduledIndex;
      }
    }, 'saveError');
  }

  Future<bool> canLeave() async {
    if (_busy || _asking) return false;
    if (!_dirty) return true;
    _asking = true;
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AppAlertDialog(
        title: Text(t('unsaved')),
        content: Text(t('leaveHelp')),
        onClose: () => Navigator.pop(ctx),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(t('stay')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'discard'),
            child: Text(t('discard')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 'save'),
            child: Text(t('saveDraft')),
          ),
        ],
      ),
    );
    _asking = false;
    if (!mounted) return false;
    if (result == 'save') {
      await _save();
      return mounted && !_dirty;
    }
    return result == 'discard';
  }

  CancellationData? _validated() {
    for (final section in [
      _Page.details,
      _Page.scope,
      _Page.rates,
      _Page.reasons,
      _Page.finance,
    ]) {
      final error = _problem(section);
      if (error != null) {
        _showDraft = true;
        _go(section, error: error);
        return null;
      }
    }
    return _contextual ? _anchoredRules(_draft) : _draft.toJson(_profile);
  }

  Future<void> _save({bool publish = false}) async {
    if (_conflict || _busy) return;
    final rules = publish ? _candidate : _validated();
    if (rules == null) return;
    await _run(() async {
      final version = _data!['version'] as int;
      final expected = _data!['draftVersion'] as int? ?? 0;
      final result = publish
          ? await _api.publish(_unit, version, _date, {
              ...rules,
              if (_accepted && _impact?['confirmation'] != null)
                'assignmentConfirmation': _impact!['confirmation'],
            }, expectedDraft: expected)
          : await _api.savePolicyDraft(
              _unit,
              version,
              _date,
              rules,
              expectedDraft: expected,
            );
      if (!mounted) return;
      _read(result, draft: !publish);
      if (publish) {
        final index = _scheduled.indexWhere(
          (s) => s['version'] == result['profileVersion'],
        );
        if (index >= 0) _scheduledIndex = index;
      }
      _go(_Page.overview, notice: publish ? 'publishedSuccess' : 'draftSaved');
    }, 'saveError');
  }

  Future<void> _review() async {
    final rules = _validated();
    if (rules == null) return;
    await _run(() async {
      final impact = await _api.previewPublication(_unit, _date, rules);
      if (!mounted) return;
      _candidate = rules;
      _impact = impact;
      _accepted = false;
      _go(_Page.preview);
    }, 'impactError');
  }

  void _edit(_Page page) {
    _beforeEdit = page == _Page.overview
        ? null
        : (
            rules: _draft.toJson(_profile),
            date: _date,
            dirty: _dirty,
            showDraft: _showDraft,
            scheduled: _scheduledIndex,
          );
    if (!_showDraft && !_hasDraft) {
      final selected = _scheduledIndex;
      _draft = PolicyDraft(_shown.toJson(_profile));
      _date = selected == null
          ? DateTime.now().toUtc()
          : DateTime.tryParse('${_scheduled[selected]['effectiveAt']}') ??
                DateTime.now().toUtc();
    }
    _showDraft = true;
    _scheduledIndex = null;
    _go(page);
  }

  void _done() {
    final problem = _problem(_page);
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    _beforeEdit = null;
    _draft.bands.sort((a, b) => b.lower!.compareTo(a.lower!));
    _go(_Page.overview);
  }

  Widget _button(
    String key,
    VoidCallback? action, {
    bool primary = false,
    String? label,
    Key? identity,
  }) {
    final id = identity ?? ValueKey('policy-$key');
    final child = Text(label ?? t(key), textAlign: TextAlign.center);
    return primary
        ? FilledButton(key: id, onPressed: _busy ? null : action, child: child)
        : TextButton(key: id, onPressed: _busy ? null : action, child: child);
  }

  List<Widget> _actions() {
    void back() => _go(_Page.overview);
    switch (_page) {
      case _Page.overview:
        return [
          if (!_empty && (!_contextual || _contextMode(_shown) == 'own'))
            _button('simulate', _simulate),
          if (_showDraft && _hasDraft) ...[
            if (_dirty) _button('saveDraft', _conflict ? null : _save),
            _button('reviewPublish', _conflict ? null : _review, primary: true),
          ],
        ];
      case _Page.backfill:
        return _backfillActions(back);
      case _Page.simulation:
        return [
          _button('back', back),
          _button('check', _calculate, primary: true),
        ];
      case _Page.preview:
        return [
          _button('back', back),
          _button(
            'publish',
            _conflicting && (!_accepted || _impact?['confirmation'] == null)
                ? null
                : () => _save(publish: true),
            primary: true,
          ),
        ];
      case _Page.compare:
        return [
          _button('back', back),
          _button('useRemote', () {
            _read(_remote!);
            back();
          }),
          _button('keepMine', () {
            final local = _draft;
            final date = _date;
            _read(_remote!);
            _draft = local;
            _date = date;
            _dirty = _showDraft = true;
            back();
          }, primary: true),
        ];
      default:
        return [
          if (_beforeEdit case final original?)
            _button('cancel', () {
              _draft = PolicyDraft(original.rules);
              _date = original.date;
              _dirty = original.dirty;
              _showDraft = original.showDraft;
              _scheduledIndex = original.scheduled;
              _beforeEdit = null;
              back();
            }),
          _button('done', _done, primary: true),
        ];
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_data == null) {
      return Center(
        child: _busy
            ? const CircularProgressIndicator()
            : Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(t('loadError')),
                  _button('retry', _load, label: t('refresh')),
                ],
              ),
      );
    }
    final content = Column(
      key: ValueKey((_page, _profile)),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_notice != null) _message(t(_notice!)),
        if (_error != null) _message(t(_error!), warning: true),
        if (_conflict && _page != _Page.compare) ...[
          if (_error != 'concurrent') _message(t('concurrent'), warning: true),
          _button('compare', () => _load(profile: _profile, compare: true)),
        ],
        if (_page == _Page.overview)
          ..._overview()
        else if (_page == _Page.backfill)
          ..._backfillSection()
        else if (_page == _Page.simulation)
          ..._simulation()
        else if (_reviewing)
          ..._comparison()
        else
          ..._section(),
      ],
    );
    final actions = _actions();
    return LayoutBuilder(
      builder: (context, box) {
        final compact =
            _page == _Page.backfill &&
            widget.onBackfillChanged != null &&
            MediaQuery.sizeOf(context).width >= 650;
        final gutter = box.maxWidth >= 640 ? 24.0 : 14.0;
        final fixed =
            box.hasBoundedHeight &&
            box.maxHeight >= 400 &&
            MediaQuery.textScalerOf(context).scale(14) <= 23;
        final footer = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_busy) const LinearProgressIndicator(),
            if (actions.isNotEmpty) ...[
              const Divider(height: 1),
              Padding(
                padding: EdgeInsets.symmetric(horizontal: gutter, vertical: 10),
                child: Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  runSpacing: 4,
                  children: actions,
                ),
              ),
            ],
          ],
        );
        final body = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(gutter, 16, gutter, 20),
              child: content,
            ),
            if (!fixed) footer,
          ],
        );
        final scroll = SingleChildScrollView(
          controller: _scroll,
          primary: false,
          child: body,
        );
        return AbsorbPointer(
          absorbing: _busy,
          child: !box.hasBoundedHeight
              ? body
              : fixed
              ? Column(
                  mainAxisSize: compact ? MainAxisSize.min : MainAxisSize.max,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Flexible(
                      fit: compact ? FlexFit.loose : FlexFit.tight,
                      child: scroll,
                    ),
                    footer,
                  ],
                )
              : scroll,
        );
      },
    );
  }
}
