import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kIsWeb;

import 'package:fstapp/components/occasion/past_occasion_years.dart';
import 'package:fstapp/components/occasion/demo/demo_occasions_section.dart';
import 'package:auto_route/auto_route.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/app_router.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/activities/activities_component_strings.dart';
import 'package:fstapp/components/information/information_model.dart';
import 'package:fstapp/components/occasion/occasion_model.dart';
import 'package:fstapp/components/unit/unit_model.dart';
import 'package:fstapp/components/information/db_information.dart';
import 'package:fstapp/components/unit/db_units.dart';
import 'package:fstapp/data_services/offline_data_service.dart';
import 'package:fstapp/components/features/feature_constants.dart';
import 'package:fstapp/components/features/feature_service.dart';
import 'package:fstapp/router_service.dart';
import 'package:fstapp/services/app_logger.dart';
import 'package:fstapp/services/connectivity_service.dart';
import 'package:fstapp/theme_config.dart';
import 'package:fstapp/components/feedback/feedack_floating_button.dart';
import 'package:fstapp/components/html/html_view.dart';
import 'package:fstapp/styles/styles_config.dart';
import 'package:fstapp/components/unit/views/occasion_card.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/widgets/header/universal_header.dart';

const double kVerticalPadding = 32.0;

/// Abstract base widget that holds the common path parameter.
abstract class UnitPageBase extends StatefulWidget {
  final int? id;

  const UnitPageBase({@pathParam this.id, super.key});
}

/// Abstract base state containing all the logic previously in _UnitPageState.
/// It is generic (<T extends UnitPageBase>) to work with any widget
/// that extends UnitPageBase.
abstract class UnitPageBaseState<T extends UnitPageBase> extends State<T> {
  UnitModel? _unit;
  List<OccasionModel> _occasions = [];
  InformationModel? _quote;
  final ScrollController _scrollController = ScrollController();
  int? _currentUnitId;

  // State for the search functionality
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = "";

  @override
  void initState() {
    super.initState();
    // Add listener for search
    _searchController.addListener(() {
      if (_searchQuery != _searchController.text.toLowerCase()) {
        setState(() {
          _searchQuery = _searchController.text.toLowerCase();
        });
      }
    });
    if (usesOfflineCatalogue) {
      ConnectivityService.isOfflineNotifier.addListener(_onConnectivityChanged);
    }
    unawaited(_initialLoad());
  }

  @protected
  bool get usesOfflineCatalogue => !kIsWeb && AppConfig.isAllUnit;

  void _onConnectivityChanged() {
    if (!ConnectivityService.isOfflineNotifier.value &&
        context.routeData.isActive) {
      unawaited(_initialLoad());
    }
  }

  // Handles the very first load when the widget is created.
  Future<void> _initialLoad() async {
    // Immediately load from cache for a faster UI response.
    final cachedOccasions = await OfflineDataService.getAllOccasions();
    if (!mounted) return;
    setState(() => _occasions = cachedOccasions);

    // Determine the ID: prioritize URL (from widget.id), then fallback to current user's unit.
    final idToLoad = widget.id ?? RightsService.currentUnit()?.id;

    try {
      await _loadDataForUnit(idToLoad);
    } catch (error) {
      AppLogger.error('Could not refresh the occasion catalogue: $error');
    }
  }

  @protected
  Future<bool> loadCatalogueContext(int? unitId) async {
    final insideOccasion =
        context.routeData.inheritedPathParams.optString(
          AppRouter.linkFormatted,
        ) !=
        null;
    // The occasion shell owns its context. Its catalogue tab only needs the
    // selected unit's public data; a unit-only bootstrap drops the occasion.
    if (!insideOccasion) {
      await RightsService.updateAppData(unitId: unitId, refreshOffline: false);
    }

    return true;
  }

  Future<void> _loadDataForUnit(int? unitId) async {
    if (usesOfflineCatalogue && ConnectivityService.isOfflineNotifier.value) {
      return;
    }
    if (!await loadCatalogueContext(unitId) || !mounted) return;

    final currentId = RightsService.currentUnit()?.id;
    if (widget.id != null && currentId != null && widget.id != currentId) {
      RouterService.goToUnit(context, currentId);
    }

    _currentUnitId = RightsService.currentUnit()?.id;

    final unit = await DbUnits.getPublicOccasions(
      AppConfig.organization,
      RightsService.currentUnit()?.id,
    );

    if (!mounted) return;

    final occasions = unit.occasions ?? [];
    await OfflineDataService.saveAllOccasions(occasions);

    final quote =
        currentId != null &&
            FeatureService.isFeatureEnabled(
              FeatureConstants.quotes,
              features: unit.features,
            )
        ? await DbInformation.getCurrentQuote(currentId)
        : null;

    // This final mounted check is correct and will catch the await above
    if (mounted) {
      setState(() {
        _unit = unit;
        _occasions = occasions;
        _quote = quote;
      });
    }
  }

  Future<void> _handleSignIn() async {
    if (RightsService.currentUnit()?.id == null) {
      if (mounted) setState(() {});
      return;
    }
    final newUnitId = RightsService.currentUnit()!.id!;

    await _loadDataForUnit(newUnitId);

    if (!mounted) return;

    if (widget.id != null) {
      await RouterService.goToUnit(context, newUnitId);
    }
  }

  @override
  void dispose() {
    if (usesOfflineCatalogue) {
      ConnectivityService.isOfflineNotifier.removeListener(
        _onConnectivityChanged,
      );
    }
    _scrollController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();

    // Filter occasions based on the search query
    final filteredOccasions = _searchQuery.isEmpty
        ? _occasions
        : _occasions.where((o) {
            final title = o.title?.toLowerCase() ?? '';
            return title.contains(_searchQuery);
          }).toList();

    final presentEvents = filteredOccasions
        .where((o) => o.startTime!.isBefore(now) && o.endTime!.isAfter(now))
        .toList();
    final upcomingEvents =
        filteredOccasions.where((o) => o.startTime!.isAfter(now)).toList();
    upcomingEvents.sort((a, b) => a.startTime!.compareTo(b.startTime!));
    final pastEvents =
        filteredOccasions.where((o) => o.endTime!.isBefore(now)).toList();

    // Define the admin callback
    VoidCallback? adminCallback;
    if (RightsService.currentUser()?.units?.isNotEmpty ?? false) {
      adminCallback = () {
        RouterService.handlePostLoginNavigation(context).then((_) {
          if (_currentUnitId != null) {
            _loadDataForUnit(_currentUnitId!);
          }
        });
      };
    }

    return Scaffold(
      floatingActionButton:
          AppConfig.isFeedbackEnabled ? const FeedbackFloatingButton() : null,
      // Ensure the button sits above the bottom safe area
      floatingActionButtonLocation: FloatingActionButtonLocation.endFloat,

      body: CustomScrollView(
        controller: _scrollController,
        cacheExtent: 500,
        slivers: [
          UniversalHeader(
            scrollController: _scrollController,
            onSignIn: _handleSignIn,
            onAdminPressed: adminCallback,
          ),
          if (RightsService.canUserSeeUnitWorkspace())
            SliverToBoxAdapter(
                child: DemoOccasionsSection(
                    key: ValueKey('demo-$_currentUnitId'),
                    showLoadFailure: false)),
          // Search Bar
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(
                  top: 16.0, left: 16.0, right: 16.0, bottom: 8.0),
              child: Center(
                child: ConstrainedBox(
                  constraints:
                      BoxConstraints(maxWidth: StylesConfig.formMaxWidth),
                  child: TextField(
                    controller: _searchController,
                    decoration: InputDecoration(
                      hintText: ActivitiesComponentStrings.hintSearchEvents,
                      prefixIcon: const Icon(Icons.search),
                      filled: true,
                      fillColor: ThemeConfig.whiteColor(context),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8.0),
                        borderSide:
                            BorderSide(color: ThemeConfig.grey300(context)),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8.0),
                        borderSide:
                            BorderSide(color: ThemeConfig.grey300(context)),
                      ),
                      suffixIcon: _searchQuery.isNotEmpty
                          ? IconButton(
                              icon: const Icon(Icons.clear),
                              onPressed: () {
                                _searchController.clear();
                              },
                            )
                          : null,
                    ),
                  ),
                ),
              ),
            ),
          ),
          // Quote section rendered as HTML in a paper-like container.
          if (_unit != null && _quote != null)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                    vertical: kVerticalPadding, horizontal: 16.0),
                child: Center(
                  child: ConstrainedBox(
                    constraints:
                        BoxConstraints(maxWidth: StylesConfig.formMaxWidth),
                    child: Container(
                      padding: const EdgeInsets.all(16.0),
                      decoration: BoxDecoration(
                        color: ThemeConfig.whiteColor(context),
                        border: Border.all(color: ThemeConfig.grey300(context)),
                        borderRadius: BorderRadius.circular(8.0),
                        boxShadow: const [
                          BoxShadow(
                            color: Colors.black12,
                            blurRadius: 4.0,
                            offset: Offset(0, 2),
                          ),
                        ],
                      ),
                      child: HtmlView(
                        html: _quote!.description ?? "",
                        isSelectable: true,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          // "Happening Now" title for present events.
          if (presentEvents.isNotEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                    vertical: 16.0, horizontal: 16.0),
                child: Text(
                  CommonStrings.happeningNow,
                  style: const TextStyle(
                      fontSize: 24, fontWeight: FontWeight.bold),
                ),
              ),
            ),
          if (presentEvents.isNotEmpty)
            _occasionGrid(presentEvents, isPresent: true),
          // "Upcoming Events" title.
          if (upcomingEvents.isNotEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                    vertical: 16.0, horizontal: 16.0),
                child: Text(
                  CommonStrings.upcomingEvents,
                  style: const TextStyle(
                      fontSize: 24, fontWeight: FontWeight.bold),
                ),
              ),
            ),
          if (upcomingEvents.isNotEmpty) _occasionGrid(upcomingEvents),
          // "Past Events" title.
          if (pastEvents.isNotEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                    vertical: 16.0, horizontal: 16.0),
                child: Text(
                  CommonStrings.pastEvents,
                  style: const TextStyle(
                      fontSize: 24, fontWeight: FontWeight.bold),
                ),
              ),
            ),
          if (pastEvents.isNotEmpty)
            ..._buildPastEvents(pastEvents),
          // Extra space below the last item.
          const SliverToBoxAdapter(
            child: SizedBox(height: 64),
          ),
        ],
      ),
    );
  }

  List<Widget> _buildPastEvents(List<OccasionModel> occasions) {
    final groups = groupPastOccasionsByYear(occasions);
    if (groups.isEmpty) return [_occasionGrid(occasions, isPast: true)];
    return [
      for (final entry in groups.entries) ...[
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
            child: Semantics(
              header: true,
              child: Text(
                '${entry.key} (${entry.value.length})',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
          ),
        ),
        _occasionGrid(entry.value, isPast: true),
      ],
    ];
  }

  Widget _occasionGrid(
    List<OccasionModel> occasions, {
    bool isPast = false,
    bool isPresent = false,
  }) => SliverPadding(
    padding: const EdgeInsets.symmetric(horizontal: 8),
    sliver: SliverLayoutBuilder(
      builder: (context, constraints) {
        const gap = 16.0;
        const minimumWidth = 280.0;
        final width = constraints.crossAxisExtent;
        final columns = math.max(
          1,
          ((width + gap) / (minimumWidth + gap)).floor(),
        );
        final cardWidth = (width - (columns - 1) * gap) / columns;
        return SliverList.builder(
          itemCount: (occasions.length / columns).ceil(),
          itemBuilder: (context, row) {
            final rowCards = occasions.skip(row * columns).take(columns);
            return Padding(
              padding: const EdgeInsets.only(bottom: gap),
              child: IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (column, occasion) in rowCards.indexed) ...[
                      if (column > 0) const SizedBox(width: gap),
                      SizedBox(
                        width: cardWidth,
                        child: OccasionCard(
                          occasion: occasion,
                          isPast: isPast,
                          isPresent: isPresent,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
        );
      },
    ),
  );
}
