import 'dart:math' as math;

import 'package:auto_route/auto_route.dart';
import 'package:festapp_core/forms.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../newsletter/newsletter_dialog.dart';
import '../newsletter/newsletter_navigation.dart';
import '../features/feature_constants.dart';

import 'package:fstapp/app_config.dart';
import 'package:fstapp/widgets/app_dialog.dart';

import 'package:fstapp/data_services/authorization_capabilities.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/services/help_destination.dart';

import '../features/form_feature.dart';
import '../forms/db_forms.dart';
import '../_shared/common_strings.dart';
import '../_shared/editor_draft_scope.dart';
import '../_shared/editor_scroll.dart';
import '../features/feature.dart';
import '../features/feature_metadata.dart';
import '../features/feature_service.dart';
import '../features/feature_settings_editor.dart';
import '../features/ticket_feature.dart';
import '../navigation/navigation_paths.dart';
import '../navigation/retained_draft_guard.dart';
import '../navigation/route_visibility.dart';
import '../ticket_layout/ticket_layout_service.dart';
import 'occasion_feature_navigation.dart';
import 'occasion_feature_editor_host.dart';
import 'occasion_features_controller.dart';
import 'occasion_settings_strings.dart';
import 'occasion_settings_layout.dart';

class OccasionFeaturesSection extends StatefulWidget {
  final List<Feature> features;
  final bool isEditingEnabled;
  final int occasionId;
  final int settingsSaveRevision;
  final Future<void> Function(TicketFeature)? onSaveTicket;
  final TicketLayoutService? ticketLayoutService;
  final OccasionFeaturesController controller;
  final VoidCallback? onReveal;
  final Future<List<FormDefinition>> Function(int, String)
  loadPaymentTimingForms;
  const OccasionFeaturesSection({
    super.key,
    required this.features,
    required this.isEditingEnabled,
    required this.occasionId,
    required this.controller,
    this.settingsSaveRevision = 0,
    this.onReveal,
    this.loadPaymentTimingForms = DbForms.getPaymentTimingForms,
    this.onSaveTicket,
    this.ticketLayoutService,
  });
  @override
  State<OccasionFeaturesSection> createState() =>
      _OccasionFeaturesSectionState();
}

class _OccasionFeaturesSectionState extends State<OccasionFeaturesSection> {
  final _search = TextEditingController();
  bool _newsletterVerified = false;
  bool _savedNewsletterEnabled = false;
  bool _newsletterAccessFailed = false;
  NewsletterCampaignOccasion? _newsletterCampaignOccasion;
  int _newsletterAccessRequest = 0;

  Feature? get _newsletterFeature => _supported
      .where((feature) => feature.code == FeatureConstants.newsletterCollection)
      .firstOrNull;

  bool _canToggle(Feature feature) =>
      widget.isEditingEnabled &&
      feature.canBeDisabled &&
      (feature.code != FeatureConstants.newsletterCollection ||
          feature.isEnabled ||
          _newsletterVerified);

  void _refreshFeatureDialog() {
    if (!_dialogAttached) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _dialogAttached) _refreshDialog?.call(() {});
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _loadNewsletterEligibility() async {
    final occasion = widget.occasionId;
    if (!widget.isEditingEnabled || _newsletterFeature == null) return;
    var eligible = false;
    try {
      eligible = await Supabase.instance.client.rpc<bool>(
        'can_enable_newsletter_collection',
        params: {'p_occasion': occasion},
      );
    } catch (_) {
      // Fail closed until the server confirms the organizer.
    }
    if (mounted && widget.occasionId == occasion && widget.isEditingEnabled) {
      setState(() => _newsletterVerified = eligible);
      _refreshFeatureDialog();
    }
  }

  Future<void> _loadNewsletterCampaignAccess() async {
    final occasionId = widget.occasionId;
    final request = ++_newsletterAccessRequest;
    if (!_savedNewsletterEnabled) return;
    NewsletterCampaignOccasion? available;
    var failed = false;
    try {
      final occasions = await NewsletterCampaignOccasion.available(
        occasionId: occasionId,
      );
      available = occasions.firstOrNull;
    } catch (_) {
      failed = true;
    }
    if (mounted &&
        request == _newsletterAccessRequest &&
        widget.occasionId == occasionId) {
      setState(() {
        _newsletterCampaignOccasion = available;
        _newsletterAccessFailed = failed;
      });
      _refreshFeatureDialog();
    }
  }

  void _readSavedNewsletterSettings() {
    _savedNewsletterEnabled = _newsletterFeature?.isEnabled == true;
    _newsletterCampaignOccasion = null;
    _newsletterAccessFailed = false;
    _loadNewsletterCampaignAccess();
  }

  Widget _newsletterCampaignButton(NewsletterCampaignOccasion occasion) =>
      FilledButton.icon(
        key: const ValueKey('open-newsletter-campaigns'),
        onPressed: () => showNewsletterCampaigns(
          context,
          occasionId: occasion.id,
          occasionTitle: occasion.title,
          openForms:
              _root != null &&
                  RightsService.hasCapability(
                    AuthorizationCapabilities.formsCatalogRead,
                  )
              ? () => _openFormSettings(null)
              : null,
        ),
        icon: const Icon(Icons.mail_outline),
        label: Text(newsletterText('openCampaigns')),
      );

  Widget _newsletterCampaignEntry(NewsletterCampaignOccasion occasion) => Card(
    margin: const EdgeInsets.only(bottom: 20),
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            newsletterText('title'),
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 4),
          Text(newsletterText('campaignEntryDescription')),
          const SizedBox(height: 12),
          _newsletterCampaignButton(occasion),
        ],
      ),
    ),
  );

  final Set<String> _visited = {};
  // Extension-based editors may construct controllers in their builders. Keep
  // their widget instance stable while a host moves, filters or changes rows.
  final Map<String, Widget> _editors = {};
  Widget _editor(Feature feature, bool visible) {
    final occasion = RightsService.currentOccasion();
    final link = occasion?.link;
    final showTiming =
        feature is FormFeature &&
        visible &&
        _root != null &&
        occasion?.id == widget.occasionId &&
        link != null &&
        RightsService.hasCapability(AuthorizationCapabilities.formsCatalogRead);
    Widget build() => buildFeatureSettingsEditor(
      context,
      feature,
      occasionId: widget.occasionId,
      readOnly: !widget.isEditingEnabled,
      ticketLayoutService: widget.ticketLayoutService,
      onSaveTicket: widget.onSaveTicket,
      loadTimingForms: showTiming
          ? () => widget.loadPaymentTimingForms(widget.occasionId, link)
          : null,
      openTimingForm: showTiming ? _openFormSettings : null,
    );
    // Ticket and form editors receive current dialog inputs without replacing their state.
    return feature is TicketFeature || feature is FormFeature
        ? build()
        : _editors.putIfAbsent(feature.code, build);
  }

  Future<void> _openFormSettings(String? formLink) async {
    final root = _root;
    final occasion = RightsService.currentOccasion();
    if (root == null || occasion?.id != widget.occasionId) return;
    final formsPath = HelpDestination.path('forms', occasion?.link);
    if (formsPath == null) return;
    final target = Uri(
      pathSegments: [
        '',
        ...Uri.parse(formsPath).pathSegments,
        if (formLink != null) ...[formLink, NavigationPaths.settings],
      ],
    );
    if (!await RetainedDraftGuard.instance.confirmPath(root, target) ||
        !mounted) {
      return;
    }
    final matches = root.matcher.matchUri(target, includePrefixMatches: false);
    if (matches == null) return;
    final closed = _dialogDone;
    if (closed != null) {
      await _closeDialog();
      await closed;
    }
    if (mounted) await root.navigateAll(matches);
  }

  final Map<String, FocusNode> _buttons = {};
  final Map<String, GlobalKey> _hosts = {};
  String? _selected;
  bool _dialogAttached = false, _closing = false;
  BuildContext? _dialogContext;
  StateSetter? _refreshDialog;
  ModalRoute<dynamic>? _dialogRoute;
  NavigatorState? _dialogNavigator;
  Future<void>? _dialogDone;
  StackRouter? _root;
  bool _routeSyncScheduled = false;
  (String, BuildContext)? _pendingReveal;

  Iterable<Feature> get _supported => widget.features.where(
    (f) =>
        AppConfig.isAppSupported ||
        !FeatureService.appSupportedFeatures.contains(f.code),
  );

  @override
  void initState() {
    super.initState();
    _visited.addAll(_supported.where((f) => f.isEnabled).map((f) => f.code));
    for (final feature in _supported) {
      _buttons[feature.code] = FocusNode();
      _hosts[feature.code] = GlobalKey();
    }
    widget.controller.onReveal = _reveal;
    _loadNewsletterEligibility();
    _readSavedNewsletterSettings();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final root = context
        .dependOnInheritedWidgetOfExactType<RouterScope>()
        ?.controller
        .root;
    if (_root != root) {
      _root?.navigationHistory.removeListener(_scheduleRouteSync);
      _root = root;
      _root?.navigationHistory.addListener(_scheduleRouteSync);
    }
    _scheduleRouteSync();
  }

  void _scheduleRouteSync() {
    if (_root == null || _routeSyncScheduled) return;
    _routeSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _routeSyncScheduled = false;
      if (mounted) _syncDialogWithRoute();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _syncDialogWithRoute() {
    final code = isVisibleRouteInstance(context)
        ? _root!.urlState.uri.queryParameters[occasionFeatureParameter]
        : null;
    final feature = _supported
        .where((feature) => feature.code == code)
        .firstOrNull;
    if (_dialogDone != null && _selected != feature?.code) {
      _dismissDialog();
      return;
    }
    if (feature != null) {
      final pending = _pendingReveal;
      _pendingReveal = null;
      _open(feature, target: pending?.$1 == code ? pending?.$2 : null);
    }
  }

  Future<void> _writeSelection(String? code, {bool replace = false}) async {
    final root = _root!;
    final uri = root.urlState.uri;
    final query = Map.of(uri.queryParametersAll);
    if (code == null) {
      query.remove(occasionFeatureParameter);
    } else {
      query[occasionFeatureParameter] = [code];
    }
    final target = uri.replace(
      query: query.isEmpty ? '' : Uri(queryParameters: query).query,
    );
    if (target == uri) {
      _scheduleRouteSync();
      return;
    }
    final matches = root.matcher.match(
      target.toString(),
      includePrefixMatches: false,
    );
    if (matches == null) return;
    if (replace) root.markUrlStateForReplace();
    await root.navigateAll(matches);
  }

  void _select(Feature feature, {BuildContext? target}) {
    if (_root == null) {
      _open(feature, target: target);
    } else if (isVisibleRouteInstance(context)) {
      _pendingReveal = target == null ? null : (feature.code, target);
      _writeSelection(feature.code);
    }
  }

  @override
  void didUpdateWidget(covariant OccasionFeaturesSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.occasionId != widget.occasionId ||
        oldWidget.isEditingEnabled != widget.isEditingEnabled) {
      _newsletterVerified = false;
      _loadNewsletterEligibility();
    }
    final savedSettingsChanged =
        oldWidget.occasionId != widget.occasionId ||
        oldWidget.settingsSaveRevision != widget.settingsSaveRevision;
    if (savedSettingsChanged) _readSavedNewsletterSettings();
    if (savedSettingsChanged ||
        oldWidget.isEditingEnabled != widget.isEditingEnabled) {
      _refreshFeatureDialog();
    }
  }

  void _reveal(String code, BuildContext? target) {
    final feature = _supported.where((f) => f.code == code).firstOrNull;
    if (feature == null) return;
    widget.onReveal?.call();
    _select(feature, target: target);
  }

  Future<void> _open(Feature feature, {BuildContext? target}) async {
    if (_selected == feature.code && _dialogAttached) {
      _revealField(target);
      return;
    }
    final previous = _dialogDone;
    if (previous != null) {
      await _dismissDialog();
      await previous;
      if (!mounted) return;
    }
    final onChanged = context
        .getInheritedWidgetOfExactType<EditorDraftScope>()
        ?.onChanged;
    setState(() {
      _selected = feature.code;
      _visited.add(feature.code);
      _dialogAttached = true;
    });
    final future = showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, refresh) {
          _dialogContext = dialogContext;
          _refreshDialog = refresh;
          _dialogRoute = ModalRoute.of(dialogContext);
          _dialogNavigator = Navigator.of(dialogContext);
          return EditorDraftScope(
            onChanged: () => onChanged?.call(),
            child: PopScope(
              canPop: false,
              onPopInvokedWithResult: (didPop, _) {
                if (!didPop) _closeDialog();
              },
              child: AppDialog(
                key: const ValueKey('occasion-feature-dialog'),
                onClose: _closeDialog,
                insetPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 16,
                ),
                constraints: const BoxConstraints(maxWidth: 680),
                clipBehavior: Clip.antiAlias,
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final padding = constraints.maxWidth < 480 ? 16.0 : 24.0;
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: EdgeInsetsDirectional.fromSTEB(
                            padding,
                            8,
                            8,
                            8,
                          ),
                          child: AppDialogHeader(
                            title: Semantics(
                              header: true,
                              child: Text(
                                FeatureMetadata.getTitle(feature.code),
                                textAlign: TextAlign.start,
                              ),
                            ),
                            onClose: _closeDialog,
                          ),
                        ),
                        const Divider(height: 1),
                        Flexible(
                          child: SingleChildScrollView(
                            key: const ValueKey('occasion-feature-dialog-body'),
                            padding: EdgeInsets.fromLTRB(
                              padding,
                              16,
                              padding,
                              24,
                            ),
                            child: _dialogAttached
                                ? _host(feature, true)
                                : const SizedBox.shrink(),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
          );
        },
      ),
    );
    _dialogDone = future;
    if (target != null && target.mounted) _revealField(target);
    try {
      await future;
    } finally {
      _dialogDone = null;
      _dialogContext = null;
      _refreshDialog = null;
      _dialogRoute = null;
      _dialogNavigator = null;
      if (mounted) {
        setState(() {
          _selected = null;
          _dialogAttached = false;
        });
        _buttons[feature.code]?.requestFocus();
        _scheduleRouteSync();
      }
    }
  }

  void _revealField(BuildContext? target) {
    if (target == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && target.mounted) revealEditorTarget(target);
    });
  }

  Future<void> _closeDialog() async {
    if (_root != null && isVisibleRouteInstance(context)) {
      await _writeSelection(null, replace: true);
    } else {
      await _dismissDialog();
    }
  }

  Future<void> _dismissDialog() async {
    if (_closing || !_dialogAttached) return;
    _closing = true;
    final dialogContext = _dialogContext;
    // Reparent the live Form back into its hidden page host in the same frame.
    // Controllers, invalid input and ticket drafts survive dialog dismissal.
    _refreshDialog?.call(() => _dialogAttached = false);
    if (mounted) setState(() => _selected = null);
    await WidgetsBinding.instance.endOfFrame;
    if (dialogContext?.mounted == true) {
      final route = _dialogRoute!;
      final navigator = _dialogNavigator!;
      if (route.isCurrent) {
        navigator.pop();
      } else if (route.isActive) {
        navigator.removeRoute(route);
      }
    }
    _closing = false;
  }

  void _toggle(Feature feature, bool value) {
    if (!_canToggle(feature)) return;
    widget.controller.saveFeature(feature.code);
    setState(() {
      feature.isEnabled = value;
      _visited.add(feature.code);
    });
    _refreshDialog?.call(() {});
    EditorDraftScope.changed(context);
  }

  @override
  void dispose() {
    widget.controller.onReveal = null;
    _root?.navigationHistory.removeListener(_scheduleRouteSync);
    final route = _dialogRoute;
    final navigator = _dialogNavigator;
    if (route != null && navigator != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (navigator.mounted && route.isActive) navigator.removeRoute(route);
      });
    }
    _search.dispose();
    for (final node in _buttons.values) {
      node.dispose();
    }
    super.dispose();
  }

  Widget _host(Feature feature, bool visible) => KeyedSubtree(
    key: _hosts[feature.code],
    child: OccasionFeatureEditorHost(
      key: ValueKey('feature-host-${feature.code}'),
      feature: feature,
      controller: widget.controller,
      visible: visible,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (feature.canBeDisabled || !feature.isEnabled) ...[
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                feature.isEnabled
                    ? OccasionSettingsStrings.enabled
                    : OccasionSettingsStrings.disabled,
              ),
              subtitle:
                  feature.code == FeatureConstants.newsletterCollection &&
                      !feature.isEnabled &&
                      !_newsletterVerified
                  ? Text(newsletterText('verificationRequired'))
                  : null,
              value: feature.isEnabled,
              onChanged: _canToggle(feature)
                  ? (value) => _toggle(feature, value)
                  : null,
            ),
            const Divider(height: 24),
          ],
          if (visible &&
              feature.code == FeatureConstants.newsletterCollection &&
              feature.isEnabled) ...[
            if (_newsletterCampaignOccasion case final occasion?)
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: _newsletterCampaignButton(occasion),
              )
            else if (!_savedNewsletterEnabled)
              Text(newsletterText('saveCollectionFirst'))
            else if (_newsletterAccessFailed)
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  onPressed: _loadNewsletterCampaignAccess,
                  icon: const Icon(Icons.refresh),
                  label: Text(newsletterText('retryCampaignAccess')),
                ),
              ),
            const SizedBox(height: 12),
          ],
          ExcludeFocus(
            excluding: !widget.isEditingEnabled,
            child: AbsorbPointer(
              absorbing: !widget.isEditingEnabled,
              child: _editor(feature, visible),
            ),
          ),
        ],
      ),
    ),
  );
  _FeatureTileExtent _measureTiles(double tileWidth) {
    final theme = Theme.of(context).textTheme;
    final inheritedStyle = DefaultTextStyle.of(context).style;
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    final locale = Localizations.localeOf(context);
    // Container padding plus its border, matching the rendered tile below.
    final contentWidth = math.max(1.0, tileWidth - 34);
    Size measure(String text, TextStyle? style, double width) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: inheritedStyle.merge(style)),
        textDirection: direction,
        textScaler: scaler,
        locale: locale,
      )..layout(maxWidth: width);
      final size = painter.size;
      painter.dispose();
      return size;
    }

    final actionNatural = measure(
      OccasionSettingsStrings.configure,
      theme.labelLarge,
      double.infinity,
    );
    final actionWidth = math.min(
      contentWidth,
      math.max(64.0, actionNatural.width.ceilToDouble() + 24),
    );
    final actionHeight = math.max(
      48.0,
      measure(
            OccasionSettingsStrings.configure,
            theme.labelLarge,
            math.max(1.0, actionWidth - 24),
          ).height.ceilToDouble() +
          16,
    );
    final statuses = [
      OccasionSettingsStrings.enabled,
      OccasionSettingsStrings.disabled,
    ];
    final statusWidth = statuses
        .map((text) => measure(text, theme.labelMedium, double.infinity).width)
        .reduce(math.max);
    final stacked = statusWidth + 68 + 12 + actionWidth > contentWidth;
    final statusHeight = statuses
        .map(
          (text) => measure(
            text,
            theme.labelMedium,
            stacked ? contentWidth - 68 : contentWidth - actionWidth - 80,
          ).height,
        )
        .reduce(math.max);
    final footerHeight = stacked
        ? math.max(48.0, statusHeight) + 8 + actionHeight
        : math.max(math.max(48.0, statusHeight), actionHeight);
    var bodyHeight = 0.0;
    // Measure the entire supported catalog, not only the current search/group.
    // A toggle or search therefore never changes the common tile extent.
    for (final feature in _supported) {
      final title = measure(
        FeatureMetadata.getTitle(feature.code),
        theme.titleMedium,
        contentWidth,
      );
      final description = measure(
        FeatureMetadata.getDescription(feature.code),
        theme.bodyMedium,
        contentWidth,
      );
      bodyHeight = math.max(bodyHeight, title.height + 8 + description.height);
    }
    return _FeatureTileExtent(
      height: (34 + bodyHeight + 16 + footerHeight).ceilToDouble() + 2,
      footerHeight: footerHeight.ceilToDouble(),
      actionWidth: actionWidth,
      actionHeight: actionHeight,
      stackedFooter: stacked,
    );
  }

  Widget _tile(Feature feature, _FeatureTileExtent extent) {
    final selected = _selected == feature.code;
    final colors = Theme.of(context).colorScheme;
    final status = Row(
      children: [
        Semantics(
          container: true,
          label: FeatureMetadata.getTitle(feature.code),
          child: Switch(
            key: ValueKey('toggle-${feature.code}'),
            value: feature.isEnabled,
            onChanged: _canToggle(feature)
                ? (value) => _toggle(feature, value)
                : null,
          ),
        ),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            feature.isEnabled
                ? OccasionSettingsStrings.enabled
                : OccasionSettingsStrings.disabled,
            style: Theme.of(context).textTheme.labelMedium,
          ),
        ),
      ],
    );
    final action = SizedBox(
      width: extent.actionWidth,
      height: extent.actionHeight,
      child: TextButton(
        style: TextButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          minimumSize: const Size(64, 48),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: VisualDensity.standard,
          textStyle: Theme.of(context).textTheme.labelLarge,
        ),
        focusNode: _buttons[feature.code],
        key: ValueKey('configure-${feature.code}'),
        onPressed: () => _select(feature),
        child: Text(
          OccasionSettingsStrings.configure,
          textAlign: TextAlign.center,
        ),
      ),
    );
    return Material(
      color: selected ? colors.primaryContainer : colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: selected ? colors.primary : colors.outlineVariant,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Semantics(
        key: ValueKey('feature-action-${feature.code}'),
        container: true,
        button: true,
        onTap: () => _select(feature),
        child: InkWell(
          onTap: () => _select(feature),
          canRequestFocus: false,
          excludeFromSemantics: true,
          borderRadius: BorderRadius.circular(12),
          child: Container(
            key: ValueKey('feature-tile-${feature.code}'),
            height: extent.height,
            padding: const EdgeInsets.all(17),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  FeatureMetadata.getTitle(feature.code),
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                Text(
                  FeatureMetadata.getDescription(feature.code),
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
                const SizedBox(height: 16),
                const Spacer(),
                SizedBox(
                  width: double.infinity,
                  height: extent.footerHeight,
                  child: extent.stackedFooter
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            status,
                            const Spacer(),
                            Align(
                              alignment: AlignmentDirectional.centerEnd,
                              child: action,
                            ),
                          ],
                        )
                      : Row(
                          children: [
                            Expanded(child: status),
                            const SizedBox(width: 12),
                            action,
                          ],
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final query = _search.text.trim().toLowerCase();
      final projection = _supported
          .where(
            (feature) =>
                query.isEmpty ||
                FeatureMetadata.getTitle(feature.code)
                    .toLowerCase()
                    .contains(query) ||
                FeatureMetadata.getDescription(feature.code)
                    .toLowerCase()
                    .contains(query),
          )
          .toList();
      final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
      final mobile =
          OccasionSettingsChapterScope.mobileOf(context) ??
          constraints.maxWidth <= 700;
      final columns = mobile
          ? 1
          : (constraints.maxWidth / textScale >= 900
                ? 3
                : constraints.maxWidth / textScale >= 600
                ? 2
                : 1);
      final tileWidth = (constraints.maxWidth - 12 * (columns - 1)) / columns;
      final tileExtent = _measureTiles(tileWidth);
      final children = <Widget>[
        if (_newsletterFeature?.isEnabled == true &&
            _newsletterCampaignOccasion != null)
          _newsletterCampaignEntry(_newsletterCampaignOccasion!),
        TextField(
          controller: _search,
          decoration: InputDecoration(
            labelText: OccasionSettingsStrings.searchFeatures,
            prefixIcon: const Icon(Icons.search),
            border: const OutlineInputBorder(),
            suffixIcon: query.isEmpty
                ? null
                : IconButton(
                    tooltip: CommonStrings.reset,
                    icon: const Icon(Icons.clear),
                    onPressed: () => setState(_search.clear),
                  ),
          ),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 24),
      ];
      for (final enabled in [true, false]) {
        final group = projection.where((f) => f.isEnabled == enabled).toList();
        if (group.isEmpty) continue;
        children.add(
          Padding(
            padding: const EdgeInsets.only(bottom: 12, top: 8),
            child: Text(
              enabled
                  ? OccasionSettingsStrings.enabledFeatures
                  : OccasionSettingsStrings.otherFeatures,
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
        );
        for (var index = 0; index < group.length; index += columns) {
          final row = group.skip(index).take(columns).toList();
          children.add(
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var cell = 0; cell < columns; cell++) ...[
                    if (cell > 0) const SizedBox(width: 12),
                    Expanded(
                      child: cell < row.length
                          ? _tile(row[cell], tileExtent)
                          : const SizedBox.shrink(),
                    ),
                  ],
                ],
              ),
            ),
          );
        }
      }
      if (projection.isEmpty) {
        children.add(Text(OccasionSettingsStrings.noFeaturesFound));
      }
      for (final feature in _supported.where(
        (f) =>
            _visited.contains(f.code) &&
            !(_dialogAttached && _selected == f.code),
      )) {
        children.add(_host(feature, false));
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      );
    },
  );
}

/// One measured geometry shared by every tile, including both feature groups.
class _FeatureTileExtent {
  final double height, footerHeight, actionWidth, actionHeight;
  final bool stackedFooter;
  const _FeatureTileExtent({
    required this.height,
    required this.footerHeight,
    required this.actionWidth,
    required this.actionHeight,
    required this.stackedFooter,
  });
}
