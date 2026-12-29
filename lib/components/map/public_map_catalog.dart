import 'dart:convert';

import 'package:festapp_core/map.dart';
import 'package:fstapp/components/icons/place_type_model.dart';
import 'package:fstapp/components/map/icon_model.dart';
import 'package:fstapp/components/map/path_group_model.dart';
import 'package:fstapp/components/occasion/occasion_model.dart';
import 'package:fstapp/services/storage_helper.dart';

typedef MapCatalogScope = ({int organization, int occasion});

MapCatalogScope? publicMapCatalogScope(
  OccasionModel? occasion,
  int organization,
) {
  final id = occasion?.id;
  if (id == null ||
      id <= 0 ||
      occasion?.isOpen != true ||
      occasion?.organization != organization) {
    return null;
  }
  return (organization: organization, occasion: id);
}

/// One complete public map catalog for a single occasion.
class PublicMapCatalog {
  const PublicMapCatalog({
    this.places = const [],
    this.paths = const [],
    this.icons = const [],
    this.placeTypes = const [],
  });

  final List<PlaceModel> places;
  final List<PathGroupsModel> paths;
  final List<IconModel> icons;
  final List<PlaceTypeModel> placeTypes;

  factory PublicMapCatalog.fromJson(Map<String, dynamic> json) {
    List<T> decode<T>(String key, T Function(Map<String, dynamic>) read) =>
        (json[key] as List).cast<Map<String, dynamic>>().map(read).toList();
    return PublicMapCatalog(
      places: decode('places', PlaceModel.fromJson)
          .where((place) => !place.isHidden && place.type != PlaceModel.groupType)
          .toList(),
      paths: decode('paths', PathGroupsModel.fromJson),
      icons: decode('icons', IconModel.fromJson),
      placeTypes: decode('placeTypes', PlaceTypeModel.fromJson),
    );
  }

  Map<String, dynamic> toJson() => {
    'places': places,
    'paths': paths,
    'icons': icons,
    'placeTypes': placeTypes,
  };
}

/// The legacy public reader has no published generation pointer. Keep all four
/// collections in a single scoped record, and replace it only after a complete
/// fetch. The versioned client-sync reader owns its own published generations.
class PublicMapCatalogStore {
  PublicMapCatalogStore({
    required this._fetch,
    this._read = StorageHelper.get,
    this._write = StorageHelper.set,
  });

  final Future<PublicMapCatalog> Function(MapCatalogScope) _fetch;
  final Future<String?> Function(String) _read;
  final Future<void> Function(String, String) _write;
  final _refreshes = <MapCatalogScope, Future<PublicMapCatalog>>{};
  int _revision = 0;

  int get revision => _revision;

  static String _key(MapCatalogScope scope) =>
      'public_map_catalog/${scope.organization}/${scope.occasion}';

  Future<PublicMapCatalog?> read(MapCatalogScope scope) async {
    try {
      final raw = await _read(_key(scope));
      if (raw == null) return null;
      return PublicMapCatalog.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  Future<void> prepare(MapCatalogScope scope) async {
    if (await read(scope) == null) await refresh(scope);
  }

  Future<PublicMapCatalog> refresh(MapCatalogScope scope) =>
      _refreshes.putIfAbsent(scope, () async {
        try {
          final catalog = await Future.sync(() => _fetch(scope));
          await _write(_key(scope), jsonEncode(catalog));
          _revision++;
          return catalog;
        } finally {
          _refreshes.remove(scope);
        }
      });
}
