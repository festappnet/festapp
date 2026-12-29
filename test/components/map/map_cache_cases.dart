import 'dart:async';
import 'dart:convert';

import 'package:festapp_core/map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/components/features/feature.dart';
import 'package:fstapp/components/features/feature_constants.dart';
import 'package:fstapp/components/icons/place_type_model.dart';
import 'package:fstapp/components/map/db_places.dart';
import 'package:fstapp/components/map/icon_model.dart';
import 'package:fstapp/components/map/path_group_model.dart';
import 'package:fstapp/components/map/public_map_catalog.dart';
import 'package:fstapp/components/occasion/occasion_link_model.dart';
import 'package:fstapp/components/occasion/occasion_model.dart';
import 'package:fstapp/components/search/db_search.dart';
import 'package:fstapp/data_services/offline_data_service.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/services/storage_helper.dart';

import '../../support/fixtures/local_storage_fixture.dart';

import 'offline_map_bundle_manager_cases.dart' as offline_map_bundle_manager;

// Scoped groups share one engine; process-global fixtures stay isolated.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('offline_map_bundle_manager', offline_map_bundle_manager.main);

  group('public map catalog', () {
    const first = (organization: 7, occasion: 123);
    const second = (organization: 7, occasion: 456);
    const otherOrganization = (organization: 8, occasion: 123);
    final storage = <String, String>{};

    setUp(storage.clear);

    PublicMapCatalogStore makeStore(
      Future<PublicMapCatalog> Function(MapCatalogScope) fetch,
    ) => PublicMapCatalogStore(
      fetch: fetch,
      read: (key) async => storage[key],
      write: (key, value) async => storage[key] = value,
    );

    PublicMapCatalog catalog(int id) => PublicMapCatalog(
      places: [PlaceModel(id: id)],
      paths: [PathGroupsModel(id: id)],
      icons: [IconModel(id: id)],
      placeTypes: [PlaceTypeModel(id: id)],
    );

    test('only binds a public map to its verified organization', () {
      final occasion = OccasionModel(
        id: first.occasion,
        organization: first.organization,
        isOpen: true,
        isHidden: false,
        isPromoted: false,
      );
      expect(publicMapCatalogScope(occasion, first.organization), first);
      expect(
        publicMapCatalogScope(occasion, otherOrganization.organization),
        isNull,
      );
      occasion.isOpen = false;
      expect(publicMapCatalogScope(occasion, first.organization), isNull);
    });

    test(
      'reopens complete map data for its own occasion and organization',
      () async {
        final store = makeStore((scope) async => catalog(scope.occasion));
        await store.refresh(first);
        await store.refresh(second);

        final reopened = makeStore(
          (scope) async => throw StateError('Offline'),
        );
        final snapshot = await reopened.read(first);
        expect(snapshot?.places.single.id, first.occasion);
        expect(snapshot?.paths.single.id, first.occasion);
        expect(snapshot?.icons.single.id, first.occasion);
        expect(snapshot?.placeTypes.single.id, first.occasion);
        expect(
          (await reopened.read(second))?.places.single.id,
          second.occasion,
        );
        expect(await reopened.read(otherOrganization), isNull);
      },
    );

    test('deduplicates in-flight refreshes and retains the last complete map on failure', () async {
      final pending = Completer<PublicMapCatalog>();
      var attempts = 0;
      final store = makeStore((scope) {
        return ++attempts == 1
            ? pending.future
            : Future.error(StateError('Incomplete map'));
      });
      final update = store.refresh(first);
      expect(identical(store.refresh(first), update), isTrue);
      pending.complete(catalog(first.occasion));
      await update;
      expect(store.revision, 1);
      await expectLater(store.refresh(first), throwsStateError);
      expect(attempts, 2);
      expect(store.revision, 1);
      expect((await store.read(first))?.places.single.id, first.occasion);
    });
  });

  group('offline place consumers', () {
    registerLocalStorageFixture();

    test('map, program and search share scoped places across an upgrade and occasion switch', () async {
      final original = RightsService.occasionLinkModel;
      addTearDown(
        () => RightsService.occasionLinkModelNotifier.value = original,
      );
      final organization = AppConfig.organization;
      const first = 71;
      const second = 72;
      void openOccasion(int id) {
        RightsService.occasionLinkModelNotifier.value = OccasionLinkModel(
          occasion: OccasionModel(
            id: id,
            organization: organization,
            isOpen: true,
            isHidden: false,
            isPromoted: false,
            features: [
              SimpleFeature(
                code: FeatureConstants.globalSearch,
                isEnabled: true,
              ),
            ],
          ),
        );
      }

      Future<void> cacheCatalog(int occasion, List<PlaceModel> places) =>
          StorageHelper.set(
            'public_map_catalog/$organization/$occasion',
            jsonEncode(PublicMapCatalog(places: places)),
          );

      await StorageHelper.set(
        'places',
        jsonEncode([PlaceModel(id: 99, title: 'Staré náměstí')]),
      );
      await cacheCatalog(first, [
        PlaceModel(id: 1, title: 'První náměstí'),
        PlaceModel(id: 3, title: 'Skryté náměstí', isHidden: true),
        PlaceModel(id: 4, title: 'Skupinové náměstí', type: PlaceModel.groupType),
      ]);
      await StorageHelper.closeDatabase('default.db');
      openOccasion(first);

      final map = await DbPlaces.readPublicCatalog((
        organization: organization,
        occasion: first,
      ));
      expect(map?.places.single.id, 1);
      expect((await OfflineDataService.getAllPlaces()).single.id, 1);
      expect((await DbSearch.search('namesti')).single.entityId, 1);

      openOccasion(second);
      expect(await OfflineDataService.getAllPlaces(), isEmpty);
      expect(await DbSearch.search('namesti'), isEmpty);

      await cacheCatalog(second, [PlaceModel(id: 2, title: 'Druhé náměstí')]);
      await DbSearch.rebuildOfflineIndex();
      expect((await OfflineDataService.getAllPlaces()).single.id, 2);
      expect((await DbSearch.search('namesti')).single.entityId, 2);

      openOccasion(first);
      expect((await DbSearch.search('namesti')).single.entityId, 1);
    });
  });
}
