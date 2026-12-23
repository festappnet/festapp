import 'package:auto_route/auto_route.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/app_router.gr.dart';
import 'package:material_ui/material_ui.dart';

@RoutePage()
class OrganizationEditRedirectPage extends StatefulWidget {
  static const String ROUTE = "organizationEdit";

  const OrganizationEditRedirectPage({super.key});

  @override
  State<OrganizationEditRedirectPage> createState() =>
      _OrganizationEditRedirectPageState();
}

class _OrganizationEditRedirectPageState
    extends State<OrganizationEditRedirectPage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final router = context.router.root;
      router.replace(
        OrganizationEditRoute(id: AppConfig.organization).copyWith(
          queryParams: router.urlState.uri.queryParametersAll,
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) =>
      const Scaffold(body: Center(child: CircularProgressIndicator()));
}
