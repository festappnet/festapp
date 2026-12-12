import 'package:auto_route/auto_route.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/app_router.gr.dart';
import 'package:fstapp/app_router.dart';
import 'package:fstapp/components/navigation/occasion_administration_boundary.dart';
import 'package:fstapp/components/navigation/routed_tab_scaffold.dart';
import 'package:fstapp/components/navigation/routed_day_tabs.dart';
import 'package:fstapp/components/navigation/retained_draft_guard.dart';

class Access extends ChangeNotifier implements AdministrationAccess {
  bool signedIn = true;
  bool allowed = true;
  String? identity;
  final List<String> requests = [];
  Future<void> Function(String)? beforeLoad;
  @override
  bool get isSignedIn => signedIn;
  @override
  String? get loadedLink => identity;
  @override
  Listenable get changes => this;
  @override
  bool canAccess({required bool reservations}) => signedIn && allowed;
  @override
  Future<bool> load(String link, {required bool reservations}) async {
    requests.add(link);
    await beforeLoad?.call(link);
    identity = link;
    notifyListeners();
    return allowed;
  }
}

class FixtureRouter extends RootStackRouter {
  final Access access;
  WidgetBuilder? formsListBuilder;
  WidgetBuilder? formSettingsBuilder;
  WidgetBuilder? ordersCurrentBuilder;
  WidgetBuilder? ordersHistoryBuilder;
  WidgetBuilder? settingsBuilder;
  WidgetBuilder? adminSettingsBuilder;
  WidgetBuilder? loadingBuilder;
  bool showHeader = false;
  bool extra = true;
  bool tabsRequireAccess = false;
  bool dirty = false;
  bool discard = false;
  int prompts = 0;
  FixtureRouter(this.access);
  @override
  List<AutoRouteGuard> get guards => [RetainedDraftGuard.instance];
  AutoRoute page(String name, String path, WidgetBuilder builder,
      {List<AutoRoute>? children}) {
    final info = PageInfo(name, builder: (data) => Builder(builder: builder));
    if (name == FormDetailRoute.name) {
      Iterable<RouteMatch> flatten(List<RouteMatch> routes) sync* {
        for (final route in routes) {
          yield route;
          yield* flatten(route.children ?? []);
        }
      }

      // Use production's entry transition while keeping backend-free content.
      final entry = flatten(AppRouter().matcher.match(
              '/occasion-a/reservations/forms/form-0/editor',
              includePrefixMatches: false)!)
          .singleWhere((route) => route.name == name);
      return AutoRoute(
          page: info, path: path, type: entry.type, children: children);
    }
    return CustomRoute(
        transitionsBuilder: TransitionsBuilders.noTransition,
        usesPathAsKey: name == ReservationsRoute.name,
        page: info,
        path: path,
        children: children);
  }

  @override
  List<AutoRoute> get routes => [
        if (adminSettingsBuilder != null)
          page(AdminRoute.name, '/:occasionLink/admin/settings',
              adminSettingsBuilder!),
        page(
            ReservationsRoute.name,
            '/:{occasionLink}/reservations',
            (context) => OccasionAdministrationBoundary(
                access: access,
                reservations: true,
                loadingBuilder: loadingBuilder,
                builder: (context) => AutoRouter(placeholder: loadingBuilder)),
            children: [
              page(
                  ReservationsTabsRoute.name,
                  '',
                  (context) => ListenableBuilder(
                      listenable: access,
                      builder: (context, _) => RoutedTabScaffold(
                              builder: showHeader
                                  ? (context, child, controller) => Scaffold(
                                      appBar: AppBar(
                                          automaticallyImplyLeading: false,
                                          title: const Text('ADMIN HEADER')),
                                      body: child)
                                  : null,
                              tabs: [
                                if (tabsRequireAccess)
                                  const RoutedTabDefinition(
                                      slug: 'email-templates',
                                      route: EmailTemplatesSectionRoute(),
                                      label: 'Email Templates',
                                      icon: Icons.email)
                                else ...[
                                  const RoutedTabDefinition(
                                      slug: 'orders',
                                      route: OrdersTabsRoute(),
                                      label: 'Orders',
                                      icon: Icons.shopping_cart),
                                  const RoutedTabDefinition(
                                      slug: 'report',
                                      route: ReportSectionRoute(),
                                      label: 'Report',
                                      icon: Icons.bar_chart),
                                ],
                                if (settingsBuilder != null)
                                  const RoutedTabDefinition(
                                      slug: 'settings',
                                      route: SettingsSectionRoute(),
                                      label: 'Settings',
                                      icon: Icons.settings),
                                if (extra &&
                                    (!tabsRequireAccess || access.allowed))
                                  const RoutedTabDefinition(
                                      slug: 'forms',
                                      route: FormsNavigationRoute(),
                                      label: 'Forms',
                                      icon: Icons.article),
                              ])),
                  children: [
                    page(EmailTemplatesSectionRoute.name, 'email-templates',
                        (_) => const Text('EMAIL TEMPLATES CONTENT')),
                    RedirectRoute(path: '', redirectTo: 'orders'),
                    page(
                        OrdersTabsRoute.name,
                        'orders',
                        (context) => const RoutedTabScaffold(tabs: [
                              RoutedTabDefinition(
                                  slug: 'current',
                                  route: OrdersCurrentRoute(),
                                  label: 'Current',
                                  icon: Icons.list),
                              RoutedTabDefinition(
                                  slug: 'history',
                                  route: OrdersHistoryRoute(),
                                  label: 'History',
                                  icon: Icons.history),
                            ]),
                        children: [
                          RedirectRoute(path: '', redirectTo: 'current'),
                          page(
                              OrdersCurrentRoute.name,
                              'current',
                              ordersCurrentBuilder ??
                                  (context) => const Text('CURRENT CONTENT')),
                          page(
                              OrdersHistoryRoute.name,
                              'history',
                              ordersHistoryBuilder ??
                                  (context) => const Text('HISTORY CONTENT'))
                        ]),
                    page(ReportSectionRoute.name, 'report',
                        (context) => const Text('REPORT CONTENT')),
                    if (settingsBuilder != null)
                      page(SettingsSectionRoute.name, 'settings',
                          settingsBuilder!),
                    page(FormsNavigationRoute.name, 'forms',
                        (context) => const AutoRouter(),
                        children: [
                          page(
                              FormsListRoute.name,
                              '',
                              (context) =>
                                  formsListBuilder?.call(context) ??
                                  const Text('FORMS LIST')),
                          page(
                              FormDetailRoute.name,
                              ':formLink',
                              (context) => RoutedTabScaffold(tabs: [
                                    const RoutedTabDefinition(
                                        slug: 'editor',
                                        route: FormEditorRoute(),
                                        label: 'Editor',
                                        icon: Icons.edit),
                                    if (formSettingsBuilder != null)
                                      const RoutedTabDefinition(
                                          slug: 'settings',
                                          route: FormSettingsRoute(),
                                          label: 'Form Settings',
                                          icon: Icons.settings),
                                    const RoutedTabDefinition(
                                        slug: 'responses',
                                        route: FormResponsesRoute(),
                                        label: 'Responses',
                                        icon: Icons.list),
                                  ]),
                              children: [
                                RedirectRoute(path: '', redirectTo: 'editor'),
                                page(
                                    FormEditorRoute.name,
                                    'editor',
                                    (context) => NavigationDraftBoundary(
                                        isDirty: () => dirty,
                                        confirm: () async {
                                          prompts++;
                                          return discard;
                                        },
                                        child: const Material(
                                            child: TextField(
                                                key: Key('draft-field'))))),
                                if (formSettingsBuilder != null)
                                  page(FormSettingsRoute.name, 'settings',
                                      formSettingsBuilder!),
                                page(
                                    FormResponsesRoute.name,
                                    'responses',
                                    (context) =>
                                        const Text('RESPONSES CONTENT'))
                              ]),
                        ]),
                  ]),
              page(NavigationNotFoundRoute.name, '*',
                  (context) => const NavigationNotFoundPage()),
            ]),
        page(
            LoginRoute.name,
            '/login',
            (context) => Text(
                'LOGIN ${context.routeData.queryParams.getString('redirect')}')),
        page(
            'DayRoute',
            '/calendar',
            (context) => RoutedDayTabs(
                days: [DateTime(2026, 10, 3), DateTime(2026, 10, 10)],
                child: const Scaffold(
                    appBar: _DayBar(),
                    body: TabBarView(
                        children: [Text('FIRST DAY'), Text('SECOND DAY')])))),
      ];
}

class _DayBar extends StatelessWidget implements PreferredSizeWidget {
  const _DayBar();
  @override
  Size get preferredSize => const Size.fromHeight(48);
  @override
  Widget build(BuildContext context) =>
      const TabBar(tabs: [Tab(text: '3 October'), Tab(text: '10 October')]);
}
