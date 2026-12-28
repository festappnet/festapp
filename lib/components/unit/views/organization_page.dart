import 'dart:async';

import 'package:auto_route/auto_route.dart';
import 'package:fstapp/app_router.dart';
import 'package:fstapp/components/navigation/root_route_navigation.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/components/unit/views/unit_page_base.dart';

@RoutePage()
class OrganizationPage extends UnitPageBase {
  static const ROUTE = "organization";

  const OrganizationPage({@pathParam super.id, super.key});

  @override
  _OrganizationPageState createState() => _OrganizationPageState();
}

class _OrganizationPageState extends UnitPageBaseState<OrganizationPage> {
  int _contextRequest = 0;

  @override
  Future<bool> loadCatalogueContext(int? unitId) async {
    if (!usesOfflineCatalogue) return super.loadCatalogueContext(unitId);

    // Resolve the tenant landing rather than replacing it with a unit-only
    // context. This also covers a cold start that recovered its connection.
    final request = ++_contextRequest;
    final pending = RightsService.pendingContextUpdate;
    if (pending != null) await pending.catchError((_) => false);
    if (!mounted ||
        request != _contextRequest ||
        context.router.root.currentPath != '/') {
      return false;
    }

    if (RightsService.currentLink == null) {
      await RightsService.updateAppData(force: true, refreshOffline: false);
    }
    if (!mounted || request != _contextRequest) return false;
    final router = context.router.root;
    if (router.currentPath != '/') return false;

    final link = RightsService.currentLink;
    if (link == null) return true;
    unawaited(
      replaceRootPath<void>(router, AppRouter.getOccasionLandingPath(link)),
    );
    return false;
  }
}
