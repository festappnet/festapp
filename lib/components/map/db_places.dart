import 'package:fstapp/data_services/authorization_capabilities.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/components/map/icon_model.dart';
import 'package:fstapp/components/map/path_group_model.dart';
import 'package:fstapp/components/map/public_map_catalog.dart';
import 'package:fstapp/components/icons/db_place_types.dart';
import 'package:fstapp/components/map/map_commands.dart';
import 'package:fstapp/components/map/map_place_model.dart';
import 'package:fstapp/database_tables/tb.dart';
import 'package:fstapp/data_services/data_extensions.dart';
import 'package:fstapp/data_services/client_sync/client_sync_projection.dart';
import 'package:fstapp/data_services/client_sync/client_sync_runtime.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:festapp_core/map.dart';

class DbPlaces {
  static final _supabase = Supabase.instance.client;
  static MapCommands get commands => _commands;
  static final MapCommands _commands = SupabaseMapCommands(_supabase);

  static final publicCatalog = PublicMapCatalogStore(
    fetch: _fetchPublicCatalog,
  );

  /// Shared public read for map rendering and offline place consumers.
  static Future<PublicMapCatalog?> readPublicCatalog(MapCatalogScope scope) =>
      ClientSyncRuntime.isV1Selected
      ? ClientSyncProjection.mapCatalog(scope)
      : publicCatalog.read(scope);

  static Future<PublicMapCatalog> _fetchPublicCatalog(
    MapCatalogScope scope,
  ) async {
    final (places, paths, icons, types) = await (
      getMapPlaces(occasionId: scope.occasion),
      _getPublicMapPaths(scope.occasion),
      getAllIcons(organizationId: scope.organization),
      DbPlaceTypes.getPublicPlaceTypes(scope.occasion),
    ).wait;
    return PublicMapCatalog(
      places: places,
      paths: paths,
      icons: icons,
      placeTypes: types,
    );
  }

  static Future<List<PlaceModel>> getMapPlaces({int? occasionId}) async {
    final rows = await _supabase
        .from(Tb.places.table)
        .select()
        .eq(Tb.places.is_hidden, false)
        .eq(
          Tb.places.occasion,
          occasionId ?? RightsService.currentOccasionId()!,
        );
    return rows
        .map(PlaceModel.fromJson)
        .where((place) => place.type != PlaceModel.groupType)
        .toList()
      ..sortPlaces();
  }

  static Future<List<PlaceModel>> getAllPlaces() async {
    if (ClientSyncRuntime.isV1Selected ||
        RightsService.hasCapability(AuthorizationCapabilities.mapPlacesWrite)) {
      return getAllPlacesForEditor();
    }
    var data = await _supabase
        .from(Tb.places.table)
        .select()
        .eq(Tb.places.occasion, RightsService.currentOccasionId()!);
    var toReturn =
        List<PlaceModel>.from(data.map((x) => PlaceModel.fromJson(x)));
    toReturn.sortPlaces();
    return toReturn;
  }

  /// Loads the versioned place rows required by the editor grid.
  static Future<List<PlaceModel>> getAllPlacesForEditor() async {
    final response = await _supabase.rpc('get_map_editor_bundle_v1', params: {
      'p_occasion': RightsService.currentOccasionId()!,
    });
    return decodeMapEditorPlacesResponse(response);
  }

  static List<PlaceModel> decodeMapEditorPlacesResponse(Object? response) {
    final data = (response as Map).cast<String, dynamic>();
    if (data['code'] != 200) {
      throw StateError('Map editor places could not be loaded');
    }
    final places = ((data['places'] as List?) ?? const [])
        .map((x) => PlaceModel.fromJson((x as Map).cast<String, dynamic>()))
        .toList();
    places.sortPlaces();
    return places;
  }

  static Future<List<PlaceModel>> getPlacesIn(List<int> ids) async {
    var data = await _supabase
        .from(Tb.places.table)
        .select()
        .inFilter(Tb.places.id, ids);
    var toReturn =
        List<PlaceModel>.from(data.map((x) => PlaceModel.fromJson(x)));
    toReturn.sortPlaces();
    return toReturn;
  }

  static Future<List<IconModel>> getAllIcons({int? organizationId}) async {
    var data = await _supabase
        .from(Tb.icons.table)
        .select()
        .eq(Tb.icons.organization, organizationId ?? AppConfig.organization);
    return List<IconModel>.from(data.map((x) => IconModel.fromJson(x)));
  }

  static Future<void> deletePlace(PlaceModel placeModel) async {
    await deletePlaceWithCommands(
      commands: _commands,
      occasionId: RightsService.currentOccasionId()!,
      place: placeModel,
    );
  }

  /// The only supported place-deletion boundary.
  ///
  /// This remains independent of the selected read projection: stale or legacy
  /// contexts must not fall back to direct table DML because that bypasses the
  /// map commit/publication contract and may lack table privileges entirely.
  static Future<void> deletePlaceWithCommands({
    required MapCommands commands,
    required int occasionId,
    required PlaceModel place,
  }) async {
    final result = await commands.deletePlace(occasionId, place);
    if (result.status == MapCommandStatus.conflict) {
      throw StateError('Place was changed by another editor');
    }
    if (result.status == MapCommandStatus.rejected) {
      throw StateError('Place delete was rejected');
    }
  }

  static Future<PlaceModel> updatePlaceWithCommands({
    required MapCommands commands,
    required int occasionId,
    required PlaceModel place,
  }) async {
    final result = await commands.savePlace(occasionId, place);
    if (result.status == MapCommandStatus.conflict) {
      throw StateError('Place was changed by another editor');
    }
    if (result.status == MapCommandStatus.rejected || result.entity == null) {
      throw StateError('Place save was rejected');
    }
    return result.entity!;
  }

  static Future<void> saveLocation(
      MapPlaceModel place, double lat, double lng) async {
    if (!RightsService.canMovePlace(place.id)) {
      throw Exception("You cannot change this place.");
    }
    final result = await _commands.movePlace(
        RightsService.currentOccasionId()!,
        PlaceModel(id: place.id, aggregateVersion: place.aggregateVersion),
        lat,
        lng);
    if (result.status == MapCommandStatus.conflict) {
      throw StateError('Place was changed by another editor');
    }
    if (result.status == MapCommandStatus.rejected || result.entity == null) {
      throw StateError('Place move was rejected');
    }
    place.aggregateVersion = result.version;
    return;
  }

  static Future<List<PathGroupsModel>> _getPublicMapPaths(int occasionId) async {
    final rows = await _supabase
        .from(Tb.path_groups.table)
        .select()
        .eq(Tb.path_groups.occasion, occasionId)
        .eq(Tb.path_groups.is_hidden, false);
    return rows.map(PathGroupsModel.fromJson).toList()..sortPathGroups();
  }

  static Future<List<PathGroupsModel>> getAllPathGroups() async {
    if (!RightsService.hasCapability(AuthorizationCapabilities.mapEditorRead)) {
      final rows = await _supabase
          .from(Tb.path_groups.table)
          .select()
          .eq(Tb.path_groups.occasion, RightsService.currentOccasionId()!);
      final paths = rows.map(PathGroupsModel.fromJson).toList();
      paths.sortPathGroups();
      return paths;
    }
    final response = await _supabase.rpc('get_map_editor_bundle_v1', params: {
      'p_occasion': RightsService.currentOccasionId()!,
    });
    final data = (response as Map).cast<String, dynamic>();
    final paths = ((data['paths'] as List?) ?? const [])
        .map(
            (x) => PathGroupsModel.fromJson((x as Map).cast<String, dynamic>()))
        .toList();
    paths.sortPathGroups();
    return paths;
  }

  static Future<void> updatePathGroup(PathGroupsModel model) async {
    final result =
        await _commands.savePath(RightsService.currentOccasionId()!, model);
    if (result.status == MapCommandStatus.conflict) {
      throw StateError('Path was changed by another editor');
    }
    if (result.status == MapCommandStatus.rejected || result.entity == null) {
      throw StateError('Path save was rejected');
    }
    final updated = result.entity!;
    model
      ..id = updated.id
      ..data = updated.data
      ..pathData = updated.pathData
      ..aggregateVersion = updated.aggregateVersion;
    return;
  }

  static Future<void> deletePathGroup(PathGroupsModel model) async {
    final result =
        await _commands.deletePath(RightsService.currentOccasionId()!, model);
    if (result.status == MapCommandStatus.conflict) {
      throw StateError('Path was changed by another editor');
    }
    if (result.status == MapCommandStatus.rejected) {
      throw StateError('Path delete was rejected');
    }
    return;
  }
}
