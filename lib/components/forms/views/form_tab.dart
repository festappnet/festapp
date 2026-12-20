import 'package:festapp_core/forms.dart';
import 'package:fstapp/components/occasion/occasion_link_model.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:fstapp/data_services/authorization_capabilities.dart';
import 'package:fstapp/router_service.dart';
import 'package:fstapp/components/forms/models/form_bundle.dart';
import 'package:fstapp/components/navigation/retained_draft_guard.dart';
import 'package:fstapp/components/navigation/navigation_paths.dart';
import 'package:auto_route/auto_route.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/app_router.dart';
import 'package:fstapp/app_router.gr.dart';
import 'package:fstapp/components/navigation/routed_tab_scaffold.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/forms/views/form_editor_content.dart';
import 'package:fstapp/components/forms/views/form_responses_content.dart';
import 'package:fstapp/components/forms/views/form_settings_content.dart';

import '../form_strings.dart';

import 'package:fstapp/components/forms/views/form_design_content.dart';

import '../db_forms.dart';
import 'form_creation_helper.dart';

import 'package:fstapp/components/_shared/breadcrumb_row.dart';
import 'package:fstapp/styles/styles_config.dart';

@RoutePage()
class FormDetailPage extends StatefulWidget {
  final String formLink;
  final Future<List<FormBundle>> Function(String)? loadForms;
  const FormDetailPage({
    super.key,
    @PathParam('formLink') required this.formLink,
    this.loadForms,
  });
  @override
  State<FormDetailPage> createState() => _FormDetailPageState();
}

class _FormDetailPageState extends State<FormDetailPage> {
  bool _ready = false;
  bool _failed = false;
  bool _switching = false;
  int _generation = 0;
  String? _link;
  List<FormBundle> _forms = [];
  String? _canonicalFormLink;
  OccasionLinkModel? _accessContext;
  OccasionLinkModel? _catalogContext;
  FormBundle? _switchTarget;
  FormBundle? _retryTarget;
  FormEditBundle? _initialEditorBundle;

  @override
  void initState() {
    super.initState();
    _accessContext = RightsService.occasionLinkModel;
    RightsService.occasionLinkModelNotifier.addListener(_contextChanged);
  }

  @override
  void dispose() {
    RightsService.occasionLinkModelNotifier.removeListener(_contextChanged);
    super.dispose();
  }

  bool _catalogAllowed(OccasionLinkModel? access) =>
      access?.capabilities[AuthorizationCapabilities.formsCatalogRead] == true;

  void _contextChanged() {
    final previous = _accessContext;
    final current = RightsService.occasionLinkModel;
    _accessContext = current;
    if (_link == null) return;
    if (previous != null &&
        current != null &&
        previous.userInfo?.id == current.userInfo?.id &&
        previous.occasion?.organization == current.occasion?.organization &&
        previous.occasion?.id == current.occasion?.id) {
      if (_catalogAllowed(previous) == _catalogAllowed(current)) {
        if (identical(_catalogContext, previous)) _catalogContext = current;
        if (_ready && !_catalogAllowed(current)) _confirmAccessLoss(current);
        return;
      }
      _catalogContext = null;
      if (_ready && !_switching) {
        if (!_catalogAllowed(current)) _confirmAccessLoss(current);
        return;
      }
    }
    _reloadAfterContextChange();
  }

  Future<void> _confirmAccessLoss(OccasionLinkModel invalidated) async {
    // Invalidation can be published synchronously before the refresh starts.
    // Keep an active draft mounted until the same scope's denial is confirmed.
    await Future<void>.value();
    await RightsService.pendingContextUpdate?.catchError((_) => false);
    if (mounted &&
        identical(_accessContext, invalidated) &&
        !RightsService.hasCapability(AuthorizationCapabilities.formsCatalogRead)) {
      _reloadAfterContextChange();
    }
  }

  void _reloadAfterContextChange() {
    setState(() {
      ++_generation;
      _forms = [];
      _catalogContext = null;
      _switchTarget = null;
      _retryTarget = null;
      _initialEditorBundle = null;
      _ready = false;
      _switching = false;
      _failed = true;
    });
    if (RightsService.currentLink == _link &&
        RightsService.hasCapability(
          AuthorizationCapabilities.formsCatalogRead,
        )) {
      _load();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final link = context.routeData.inheritedPathParams.getString(
      AppRouter.linkFormatted,
    );
    if (_link != link) {
      _link = link;
      _load();
    }
  }

  @override
  void didUpdateWidget(FormDetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.formLink != widget.formLink) {
      final target = _switchTarget;
      _switchTarget = null;
      if (target != null &&
          target.definition.link == widget.formLink &&
          _canSwitchFromCatalog(target)) {
        _loadSwitchedForm(target);
      } else {
        _load();
      }
    }
  }

  Future<void> _load() async {
    final generation = ++_generation;
    final link = _link!;
    final access = RightsService.occasionLinkModel;
    _ready = false;
    _failed = false;
    _switching = false;
    _retryTarget = null;
    _initialEditorBundle = null;
    try {
      final List<FormBundle> objects;
      var canonical = widget.formLink;
      if (widget.loadForms != null) {
        objects = await widget.loadForms!(link);
      } else {
        final loaded = await DbForms.getFormsForRoute(link, widget.formLink);
        objects = loaded.forms;
        canonical = loaded.canonical;
      }
      if (!mounted || generation != _generation) return;
      _canonicalFormLink = canonical;
      RouterService.canonicalizePublicLink(
        'occasion',
        link,
        RightsService.currentLink,
      );
      if (canonical != widget.formLink) {
        final path = context.router.root.urlState.uri;
        final parts = path.pathSegments.toList();
        final formsIndex = parts.indexOf(NavigationPaths.forms);
        final index = formsIndex >= 0 && formsIndex + 1 < parts.length
            ? formsIndex + 1
            : -1;
        if (index >= 0) {
          parts[index] = canonical;
          context.router.root.markUrlStateForReplace();
          await context.router.root.navigatePath(
            path.replace(pathSegments: ['', ...parts]).toString(),
          );
        }
      }
      if (!mounted || generation != _generation) return;
      setState(() {
        _forms = objects;
        _catalogContext = access;
        _ready =
            RightsService.currentLink == link &&
            objects.any(
              (f) =>
                  f.definition.link == (_canonicalFormLink ?? widget.formLink),
            );
        _failed = !_ready;
      });
    } catch (_) {
      if (mounted && generation == _generation) setState(() => _failed = true);
    }
  }

  bool _canSwitchFromCatalog(FormBundle target) =>
      _catalogContext != null &&
      identical(_catalogContext, RightsService.occasionLinkModel) &&
      RightsService.currentLink == _link &&
      RightsService.hasCapability(AuthorizationCapabilities.formsCatalogRead) &&
      target.definition.occasionId != null &&
      target.definition.occasionId == RightsService.currentOccasionId();

  Future<void> _loadSwitchedForm(FormBundle target) async {
    final generation = ++_generation;
    final expected = target.definition;
    _canonicalFormLink = expected.link;
    _initialEditorBundle = null;
    _retryTarget = null;
    _switching = true;
    try {
      final bundle = await DbForms.getFormForEdit(expected.link!);
      if (!mounted || generation != _generation) return;
      if (!_canSwitchFromCatalog(target)) {
        _reloadAfterContextChange();
        return;
      }
      final actual = bundle?.form.definition;
      if (actual == null ||
          actual.id != expected.id ||
          actual.link != expected.link ||
          actual.occasionId != expected.occasionId) {
        setState(() {
          _load();
        });
        return;
      }
      setState(() {
        _initialEditorBundle = bundle;
        _switching = false;
      });
      _acceptSavedForm(actual);
    } catch (error) {
      if (!mounted || generation != _generation) return;
      if (error is PostgrestException && error.code == '42501') {
        setState(() {
          _ready = false;
          _failed = true;
          _switching = false;
          _forms = [];
          _catalogContext = null;
        });
        await RightsService.refreshAfterAuthorizationDenial(error: error);
      } else {
        setState(() {
          _switching = false;
          _retryTarget = target;
        });
      }
    }
  }

  FormEditBundle? _takeInitialEditorBundle() {
    final bundle = _initialEditorBundle;
    _initialEditorBundle = null;
    return bundle;
  }

  void _acceptSavedForm(FormDefinition saved) {
    final link = _canonicalFormLink ?? widget.formLink;
    if (saved.link != link) return;
    final index = _forms.indexWhere(
      (form) => form.definition.link == link && form.definition.id == saved.id,
    );
    if (index < 0 || _forms[index].definition.title == saved.title) return;

    final listed = _forms[index];
    setState(() {
      _forms = List.of(_forms);
      _forms[index] = listed.withDefinition(
        listed.definition.copyWith(title: saved.title),
      );
    });
  }

  void _back() {
    RetainedDraftGuard.instance.leaveOwner(
      context,
      () => context.router.replaceAll([
        PageRouteInfo(
          FormsListRoute.name,
          rawQueryParams: {
            ...context.router.root.urlState.uri.queryParametersAll,
            'list': 'true',
          },
        ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_failed)
      return Scaffold(
        appBar: AppBar(
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: _back,
          ),
        ),
        body: const Center(child: Text('Not found or access denied')),
      );
    if (!_ready) return const Center(child: CircularProgressIndicator());
    return FormRouteScope(
      identity: _canonicalFormLink ?? widget.formLink,
      onDeleted: _back,
      onSaved: _acceptSavedForm,
      takeInitialEditorBundle: _takeInitialEditorBundle,
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: false,
          centerTitle: false,
          elevation: 0,
          toolbarHeight: 44,
          title: _buildBreadcrumbs(),
        ),
        body: _buildBody(),
      ),
    );
  }

  Widget _buildBody() {
    if (_switching) return const Center(child: CircularProgressIndicator());
    final retry = _retryTarget;
    if (retry == null) return AutoRouter(key: ValueKey(widget.formLink));
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(CommonStrings.unexpectedError),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: () => setState(() {
              if (_canSwitchFromCatalog(retry)) {
                _loadSwitchedForm(retry);
              } else {
                _load();
              }
            }),
            child: Text(CommonStrings.retry),
          ),
        ],
      ),
    );
  }

  static const _createFormAction = 'create-or-copy-form';
  bool get _canCreateForm =>
      !RightsService.isDemoReadOnly &&
      RightsService.hasCapability(AuthorizationCapabilities.formsCreate);

  Widget _buildBreadcrumbs() {
    final color = Theme.of(context).appBarTheme.foregroundColor ?? Colors.white;
    final selected = _forms.firstWhere(
      (form) => form.definition.link == (_canonicalFormLink ?? widget.formLink),
    );
    final title = Text(
      selected.definition.toString(),
      style: TextStyle(
        fontSize: 16,
        color: color,
        fontWeight: _forms.length <= 1 ? FontWeight.bold : FontWeight.normal,
      ),
    );
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: BreadcrumbRow(
        children: [
          InkWell(
            onTap: _back,
            borderRadius: BorderRadius.circular(StylesConfig.commonRoundness),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IgnoreBaseline(
                  child: Icon(Icons.article_outlined, size: 20, color: color),
                ),
                const SizedBox(width: 6),
                Text(
                  FormStrings.formsTitle,
                  style: TextStyle(fontSize: 16, color: color),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              '/',
              style: TextStyle(fontSize: 14, color: color.withOpacity(0.4)),
            ),
          ),
          if (_forms.length <= 1 && !_canCreateForm)
            InkWell(
              onTap: () =>
                  resetNestedTabs(context.router, FormDetailRoute.name),
              child: title,
            )
          else
            PopupMenuButton<Object>(
              elevation: 0,
              onSelected: (selection) {
                if (selection == _createFormAction) {
                  RetainedDraftGuard.instance.leaveOwner(
                    context,
                    () => FormCreationHelper.showCreateOrCopyFormDialog(
                      context,
                      occasionLink: _link!,
                      onFormCreated: _back,
                    ),
                  );
                  return;
                }
                final form = selection as FormBundle;
                if (form.definition.link ==
                    (_canonicalFormLink ?? widget.formLink)) {
                  if (!_switching && _retryTarget == null) {
                    resetNestedTabs(context.router, FormDetailRoute.name);
                  }
                } else {
                  RetainedDraftGuard.instance.leaveOwner(context, () async {
                    _switchTarget = form;
                    try {
                      await context.router.navigate(
                        FormDetailRoute(
                          formLink: form.definition.link!,
                          children: const [
                            FormTabsRoute(children: [FormEditorRoute()]),
                          ],
                        ),
                      );
                    } catch (_) {
                      if (identical(_switchTarget, form)) _switchTarget = null;
                      rethrow;
                    }
                  });
                }
              },
              itemBuilder: (_) => <PopupMenuEntry<Object>>[
                ..._forms
                    .map(
                      (form) => PopupMenuItem<Object>(
                        value: form,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(form.definition.toString()),
                            if (form.definition.id == selected.definition.id)
                              Icon(
                                Icons.check,
                                color: Theme.of(context).colorScheme.primary,
                              ),
                          ],
                        ),
                      ),
                    )
                    .toList(),
                if (_canCreateForm) ...[
                  const PopupMenuDivider(),
                  PopupMenuItem<Object>(
                    value: _createFormAction,
                    child: Text(FormStrings.createNewForm),
                  ),
                ],
              ],
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    title,
                    const SizedBox(width: 8),
                    Transform.scale(
                      scaleY: 0.8,
                      child: Icon(
                        Icons.unfold_more_rounded,
                        size: 20,
                        color: color.withOpacity(0.7),
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class FormRouteScope extends InheritedWidget {
  final String identity;
  final VoidCallback onDeleted;
  final ValueChanged<FormDefinition> onSaved;
  final FormEditBundle? Function()? takeInitialEditorBundle;
  const FormRouteScope({
    super.key,
    required this.identity,
    required this.onDeleted,
    required this.onSaved,
    this.takeInitialEditorBundle,
    required super.child,
  });
  static FormRouteScope of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<FormRouteScope>()!;
  @override
  bool updateShouldNotify(FormRouteScope oldWidget) =>
      oldWidget.identity != identity;
}

@RoutePage(name: 'FormTabsRoute')
class FormTab extends StatelessWidget {
  const FormTab({super.key});
  @override
  Widget build(BuildContext context) {
    Localizations.localeOf(context);
    return RoutedTabScaffold(tabs: [
      RoutedTabDefinition(
          slug: NavigationPaths.editor,
          route: const FormEditorRoute(),
          label: FormStrings.tabForm,
          icon: Icons.data_object),
      RoutedTabDefinition(
          slug: NavigationPaths.settings,
          route: const FormSettingsRoute(),
          label: CommonStrings.settings,
          icon: Icons.settings),
      RoutedTabDefinition(
          slug: NavigationPaths.design,
          route: const FormDesignRoute(),
          label: FormStrings.tabDesign,
          icon: Icons.palette),
      RoutedTabDefinition(
          slug: NavigationPaths.responses,
          route: const FormResponsesRoute(),
          label: FormStrings.tabResponses,
          icon: Icons.list),
    ]);
  }
}

@RoutePage()
class FormEditorPage extends StatelessWidget {
  const FormEditorPage({super.key});
  @override
  Widget build(BuildContext context) {
    final scope = FormRouteScope.of(context);
    return FormEditorContent(
      formLink: scope.identity,
      onSaved: scope.onSaved,
      takeInitialBundle: scope.takeInitialEditorBundle,
    );
  }
}

@RoutePage()
class FormSettingsPage extends StatelessWidget {
  const FormSettingsPage({super.key});
  @override
  Widget build(BuildContext context) {
    final scope = FormRouteScope.of(context);
    return FormSettingsContent(
        formLink: scope.identity,
        onActionCompleted: scope.onDeleted,
        onSaved: scope.onSaved,
        onOpenEditor: () => context.tabsRouter.navigate(const FormEditorRoute()));
  }
}

@RoutePage()
class FormDesignPage extends StatelessWidget {
  const FormDesignPage({super.key});
  @override
  Widget build(BuildContext context) {
    final scope = FormRouteScope.of(context);
    return FormDesignContent(
        formLink: scope.identity,
        onActionCompleted: scope.onDeleted,
        onSaved: scope.onSaved);
  }
}

@RoutePage()
class FormResponsesPage extends StatelessWidget {
  const FormResponsesPage({super.key});
  @override
  Widget build(BuildContext context) {
    final scope = FormRouteScope.of(context);
    return FormResponsesContent(formLink: scope.identity);
  }
}
