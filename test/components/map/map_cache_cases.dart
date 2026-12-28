import 'dart:async';

import 'package:festapp_core/map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/components/icons/place_type_model.dart';
import 'package:fstapp/components/map/icon_model.dart';
import 'package:fstapp/components/map/path_group_model.dart';
import 'package:fstapp/components/map/public_map_catalog.dart';
import 'package:fstapp/components/occasion/occasion_model.dart';

import 'offline_map_bundle_manager_cases.dart' as offline_map_bundle_manager;

// Scoped groups share one engine; process-global fixtures stay isolated.
void main() {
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
      await expectLater(store.refresh(first), throwsStateError);
      expect(attempts, 2);
      expect((await store.read(first))?.places.single.id, first.occasion);
    });
  });
}
