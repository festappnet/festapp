import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/components/search/offline_search_index.dart';
import 'package:fstapp/data_services/auth_service.dart';
import 'package:fstapp/services/app_logger.dart';
import 'package:fstapp/services/connectivity_service.dart';
import 'package:fstapp/services/webmail_session.dart';
import 'package:html/parser.dart' as html;
import 'package:html/dom.dart' as dom;
import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

final _uuid = RegExp(r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$');
final _words = RegExp(r'\s+');
List<String> _terms(String query) =>
    normalizeSearchText(query)
        .split(_words)
        .where((s) => s.isNotEmpty)
        .toSet()
        .toList();

/// Plain text only. Never hand received markup, styles or URLs to a renderer.
class OfflineMailMessage {
  OfflineMailMessage._(this.values, this.inlineIds);
  final Map<String, Object?> values;
  final List<String> inlineIds;
  String get id => values['id'] as String;
  String get body => values['body'] as String;
  int get date => values['stamp'] as int;
  bool matches(String query) =>
      _terms(query).every((values['search'] as String).contains);

  factory OfflineMailMessage.fromJson(Map<String, dynamic> row) {
    final markup = row['html'] as String? ?? '';
    final cids = <String>{};
    var plain = '';
    if (markup.isNotEmpty) {
      final doc = html.parse(markup);
      for (final node in doc.querySelectorAll(
        'script,style,template,noscript,iframe,object,svg,head',
      )) {
        node.remove();
      }
      for (final img in doc.querySelectorAll('img')) {
        final src = img.attributes['src'] ?? '';
        if (src.toLowerCase().startsWith('cid:')) {
          cids.add(src.substring(4).replaceAll(RegExp(r'^<|>$'), ''));
        }
      }
      for (final node in doc.querySelectorAll(
        'br,p,div,tr,li,h1,h2,h3,h4,h5,h6,blockquote',
      )) {
        node.append(dom.Text('\n'));
      }
      plain = (doc.body?.text ?? '')
          .replaceAll(RegExp(r'\n{3,}'), '\n\n')
          .trim();
    }
    final text = (row['text'] as String? ?? '').trim();
    final body = text.isEmpty ? plain : text;
    final attachments = (row['attachments'] as List? ?? const [])
        .whereType<Map>();
    final images = <String, int>{
      for (final file in attachments)
        if (cids.contains(file['cid']) &&
            const {
              'image/png',
              'image/jpeg',
              'image/webp',
              'image/gif',
            }.contains(file['type']) &&
            file['id'] is String &&
            _uuid.hasMatch(file['id']))
          file['id'] as String: file['size'] as int? ?? 0,
    };
    String list(String name) => (row[name] as List? ?? const []).join(', ');
    final sender = [
      row['fromName'],
      row['from'],
    ].whereType<String>().join(' ').trim();
    final recipients = [
      list('to'),
      list('cc'),
    ].where((s) => s.isNotEmpty).join(', ');
    final subject = row['subject'] as String? ?? '';
    final files = attachments
        .map((a) => a['name'])
        .whereType<String>()
        .join(', ');
    final id = row['id'] as String;
    if (id.isEmpty) throw const FormatException('Missing message id');
    return OfflineMailMessage._({
      'id': id,
      'box': row['mailboxId'] as String,
      'stamp': DateTime.parse(row['date'] as String).microsecondsSinceEpoch,
      'folder': row['folder'] ?? 'inbox',
      'seen': row['read'] == true ? 1 : 0,
      'subject': subject,
      'sender': sender,
      'recipients': recipients,
      'files': files,
      'body': body,
      'inlineSizes': jsonEncode(images),
      'search': normalizeSearchText(
        [
          sender,
          recipients,
          subject,
          list('labels'),
          files,
          body,
          if (text.isNotEmpty && plain != text) plain,
        ].join('\n'),
      ),
    }, images.keys.toList());
  }
}

List<OfflineMailMessage> _parsePage(List<dynamic> rows) => rows
    .map((row) => OfflineMailMessage.fromJson(row as Map<String, dynamic>))
    .toList();

/// The server sorts by changed_at DESC, id. Bound each page to the last
/// timestamp, skipping only rows already consumed in that timestamp's tie.
Future<void> syncMailboxPages(
  String mailboxId,
  Future<List<dynamic>> Function(Map<String, dynamic>) load,
  Future<void> Function(List<OfflineMailMessage>) save,
) async {
  const size = 100;
  var remaining = offlineMailboxLimit;
  int? boundary;
  var ties = 0;
  String? lastId;
  while (remaining > 0) {
    final rows = await load({
      'mailboxId': mailboxId,
      'limit': size,
      'offset': ties,
      if (boundary != null)
        'before': DateTime.fromMicrosecondsSinceEpoch(
          boundary + 1,
          isUtc: true,
        ).toIso8601String(),
    });
    if (rows.isEmpty) return;
    if (rows.length > size) {
      throw const FormatException('Unexpected mail page size');
    }
    if (rows.any((row) => row is! Map || row['mailboxId'] != mailboxId)) {
      throw const FormatException('Unexpected mailbox');
    }
    final page = await compute(_parsePage, rows);
    final next = page.last.date;
    if (boundary != null &&
        (page.first.date > boundary || page.last.id == lastId)) {
      throw const FormatException('Invalid mail cursor');
    }
    await save(page);
    remaining -= page.length;
    if (page.length < size) return;
    ties =
        (next == boundary ? ties : 0) +
        page.where((item) => item.date == next).length;
    boundary = next;
    lastId = page.last.id;
  }
}

const offlineMailboxLimit = 1000;
const _pictureBudget = 128 * 1024 * 1024;

typedef MailRow = Map<String, Object?>;

/// Mail belongs to an account, independently of any selected occasion. SQLite
/// keeps bodies and attachments off the heap until the reader opens a message.
class OfflineMail {
  OfflineMail(this.organization, this.userId, this.platform)
    : owner = '$organization/$userId',
      _session = webmailSessionId(Supabase.instance.client.auth.currentSession);

  final int organization;
  final String userId;
  final String platform;
  final String owner;
  final String? _session;
  static final changed = ValueNotifier<int>(0);
  static final scopeChanged = ValueNotifier<int>(0);
  static final _running = <String>{};
  static final _blocked = <String>{};
  static final _recent = <String, DateTime>{};
  static final _contexts = <String, Future<bool>>{};
  static final _epochs = <String, int>{};
  static Future<Database> get _db => openDatabase(
    'offline_mail.db',
    version: 1,
    onConfigure: (db) async {
      await db.execute('PRAGMA foreign_keys=ON');
      await db.rawQuery('PRAGMA secure_delete=ON');
    },
    onCreate: (db, _) async {
      await db.execute(
        'CREATE TABLE access(owner TEXT PRIMARY KEY, session TEXT, synced INTEGER, images INTEGER NOT NULL DEFAULT 1)',
      );
      await db.execute(
        'CREATE TABLE boxes(owner TEXT, box TEXT, name TEXT, PRIMARY KEY(owner,box), FOREIGN KEY(owner) REFERENCES access ON DELETE CASCADE)',
      );
      await db.execute(
        '''CREATE TABLE messages(owner TEXT, box TEXT, id TEXT, stamp INTEGER,
        folder TEXT, seen INTEGER, subject TEXT, sender TEXT, recipients TEXT,
        files TEXT, body TEXT, inlineSizes TEXT, search TEXT, generation INTEGER,
        PRIMARY KEY(owner,box,id), FOREIGN KEY(owner,box) REFERENCES boxes ON DELETE CASCADE)''',
      );
      await db.execute(
        'CREATE INDEX by_date ON messages(owner, stamp DESC, id)',
      );
      await db.execute(
        '''CREATE TABLE pictures(owner TEXT, box TEXT, id TEXT, file TEXT,
        part INTEGER, bytes BLOB, PRIMARY KEY(owner,box,id,file,part),
        FOREIGN KEY(owner,box,id) REFERENCES messages ON DELETE CASCADE)''',
      );
    },
  );

  bool get authorized =>
      AppConfig.webmailEnabled &&
      organization == AppConfig.backendActivationCanonicalOrganizationId &&
      organization == AppConfig.organization &&
      const {'ios', 'android'}.contains(platform) &&
      _session != null &&
      AuthService.privateCacheOwner == owner &&
      webmailSessionId(Supabase.instance.client.auth.currentSession) ==
          _session;

  static Future<void> clear(String owner) async {
    if (kIsWeb ||
        !AppConfig.webmailEnabled ||
        !const {
          TargetPlatform.android,
          TargetPlatform.iOS,
        }.contains(defaultTargetPlatform)) {
      return;
    }
    _blocked.add(owner);
    scopeChanged.value++;
    _recent.remove(owner);
    _epochs[owner] = (_epochs[owner] ?? 0) + 1;
    await (await _db).delete('access', where: 'owner=?', whereArgs: [owner]);
  }

  Future<MailRow?> _access([DatabaseExecutor? executor]) async {
    if (!authorized || _blocked.contains(owner)) return null;
    final db = executor ?? await _db;
    final rows = await db.query(
      'access',
      where: 'owner=? AND session=?',
      whereArgs: [owner, _session],
    );
    return authorized && !_blocked.contains(owner) ? rows.firstOrNull : null;
  }

  Future<bool> hasLocalAccess() async => await _access() != null;
  Future<DateTime?> lastSync() async {
    final time = (await _access())?['synced'] as int?;
    return time == null ? null : DateTime.fromMillisecondsSinceEpoch(time);
  }

  Future<bool?> imagesEnabled() async {
    final row = await _access();
    return row == null ? null : row['images'] == 1;
  }

  Future<void> setImages(bool enabled) async {
    await (await _db).transaction((tx) async {
      if (await _access(tx) == null) return;
      await tx.update(
        'access',
        {'images': enabled ? 1 : 0},
        where: 'owner=?',
        whereArgs: [owner],
      );
      if (!enabled) {
        await tx.delete('pictures', where: 'owner=?', whereArgs: [owner]);
      }
    });
    if (enabled) unawaited(_downloadImages());
  }

  static bool denied(PostgrestException error) =>
      error.code == '42501' || error.message == 'webmail_access_denied';

  static Future<dynamic> _rpc(String action, Map<String, dynamic> data) =>
      Supabase.instance.client
          .rpc('webmail', params: {'p_action': action, 'p_data': data})
          .timeout(const Duration(seconds: 30));

  /// Always ask the server online. A transient failure leaves the last
  /// authorized scope intact. A successful context removes lost boxes first.
  Future<bool> refresh({bool sync = false}) async {
    if (ConnectivityService.isOfflineNotifier.value) return hasLocalAccess();
    final key = '$owner/$_session';
    final epoch = _epochs[owner] ?? 0;
    final allowed = await _contexts.putIfAbsent(
      key,
      () => _refreshContext(epoch).whenComplete(() {
        _contexts.remove(key);
      }),
    );
    if (sync && allowed && authorized && epoch == (_epochs[owner] ?? 0)) {
      unawaited(_sync(epoch));
    }
    return allowed;
  }

  Future<bool> _refreshContext(int epoch) async {
    try {
      final result = await _rpc('context', {});
      final allowed = (result['organizations'] as List).whereType<Map>().any(
        (org) =>
            org['id'] == organization &&
            org['enabled'] == true &&
            org[platform == 'ios' ? 'mobileIos' : 'mobileAndroid'] == true,
      );
      final boxes = <String, String>{
        for (final box in (result['mailboxes'] as List).whereType<Map>())
          if (allowed && box['organization'] == organization)
            box['id'] as String: (box['address'] ?? box['name']) as String,
      };
      if (webmailSessionId(Supabase.instance.client.auth.currentSession) !=
              _session ||
          epoch != (_epochs[owner] ?? 0)) {
        return false;
      }
      if (boxes.isEmpty) {
        await clear(owner);
        return false;
      }
      // A token refresh may have completed just before the app's assurance
      // observer. Bind the read model to this exact verified token.
      if (!authorized && !await AuthService.authorizePrivateCache()) {
        await clear(owner);
        return false;
      }
      if (!authorized || epoch != (_epochs[owner] ?? 0)) return false;
      try {
        var scopeUpdated = false;
        await (await _db).transaction((tx) async {
          if (!authorized || epoch != (_epochs[owner] ?? 0)) return;
          final prior = await tx.query(
            'boxes',
            where: 'owner=?',
            whereArgs: [owner],
          );
          if (!setEquals(
            prior.map((row) => row['box']).toSet(),
            boxes.keys.toSet(),
          )) {
            scopeUpdated = true;
            _recent.remove(owner);
          }
          await tx.insert('access', {
            'owner': owner,
            'session': _session,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
          await tx.update(
            'access',
            {'session': _session},
            where: 'owner=?',
            whereArgs: [owner],
          );
          for (final box in prior) {
            if (!boxes.containsKey(box['box'])) {
              await tx.delete(
                'boxes',
                where: 'owner=? AND box=?',
                whereArgs: [owner, box['box']],
              );
            }
          }
          for (final entry in boxes.entries) {
            await tx.insert('boxes', {
              'owner': owner,
              'box': entry.key,
              'name': entry.value,
            }, conflictAlgorithm: ConflictAlgorithm.ignore);
            await tx.update(
              'boxes',
              {'name': entry.value},
              where: 'owner=? AND box=?',
              whereArgs: [owner, entry.key],
            );
          }
        });
        if (authorized && epoch == (_epochs[owner] ?? 0)) {
          _blocked.remove(owner);
          if (scopeUpdated) scopeChanged.value++;
        }
      } catch (error) {
        _blocked.add(owner);
        scopeChanged.value++;
        AppLogger.error(
          'Offline mail storage unavailable: ${error.runtimeType}',
        );
      }
      return true;
    } on PostgrestException catch (error) {
      if (!denied(error)) rethrow;
      if (epoch == (_epochs[owner] ?? 0) &&
          webmailSessionId(Supabase.instance.client.auth.currentSession) ==
              _session) {
        await clear(owner);
      }
      return false;
    }
  }

  Future<void> _sync(int epoch) async {
    // Repeated foreground/route events check grants but do not immediately
    // redownload a full mailbox. Interrupted syncs can retry right away.
    final previous = _recent[owner];
    if (previous != null &&
        DateTime.now().difference(previous) < const Duration(minutes: 2)) {
      return;
    }
    if (!_running.add(owner)) return;
    final generation = DateTime.now().microsecondsSinceEpoch;
    bool current() =>
        authorized &&
        epoch == (_epochs[owner] ?? 0) &&
        !ConnectivityService.isOfflineNotifier.value;
    try {
      final db = await _db;
      final scope = await boxes();
      if (scope.isEmpty) return;
      for (final box in scope.keys) {
        await syncMailboxPages(
          box,
          (params) async {
            if (!current()) throw StateError('Mail sync interrupted');
            return await _rpc('list', params) as List;
          },
          (page) async {
            await db.transaction((tx) async {
              if (!current()) throw StateError('Mail access changed');
              final batch = tx.batch();
              for (final item in page) {
                final values = {
                  ...item.values,
                  'owner': owner,
                  'generation': generation,
                };
                // REPLACE would cascade-delete saved pictures on every refresh.
                batch.insert('messages', {
                  'owner': owner,
                  'box': box,
                  'id': item.id,
                }, conflictAlgorithm: ConflictAlgorithm.ignore);
                batch.update(
                  'messages',
                  values,
                  where: 'owner=? AND box=? AND id=?',
                  whereArgs: [owner, box, item.id],
                );
              }
              await batch.commit(noResult: true);
              await tx.rawDelete(
                '''DELETE FROM messages WHERE rowid IN
              (SELECT rowid FROM messages WHERE owner=? AND box=?
               ORDER BY generation DESC, stamp DESC,id LIMIT -1 OFFSET ?)''',
                [owner, box, offlineMailboxLimit],
              );
            });
          },
        );
        if (!current()) return;
        // Interrupted passes retain previously saved mail, including older pages.
        await db.delete(
          'messages',
          where: 'owner=? AND box=? AND generation<>?',
          whereArgs: [owner, box, generation],
        );
      }
      if (!current()) return;
      await db.update(
        'access',
        {'synced': DateTime.now().millisecondsSinceEpoch},
        where: 'owner=? AND session=?',
        whereArgs: [owner, _session],
      );
      _recent[owner] = DateTime.now();
      changed.value++;
      await _downloadImages();
    } catch (error) {
      if (error is PostgrestException && denied(error) && current()) {
        await clear(owner);
      } else {
        AppLogger.error('Offline mail sync interrupted: ${error.runtimeType}');
      }
    } finally {
      _running.remove(owner);
    }
  }

  static final _downloading = <String>{};
  static final _rescan = <String>{};

  Future<void> _downloadImages() async {
    if (!_downloading.add(owner)) {
      _rescan.add(owner);
      return;
    }
    final client = http.Client();
    try {
      final origin = Uri.parse(AppConfig.webmailOrigin);
      if (origin.scheme != 'https' ||
          origin.host.isEmpty ||
          origin.toString() != origin.origin) {
        return;
      }
      final db = await _db;
      if (await imagesEnabled() != true) return;
      final rows = await db.rawQuery(
        '''SELECT box,id,inlineSizes FROM messages
        WHERE owner=? AND inlineSizes<>'{}' ORDER BY stamp DESC,id''',
        [owner],
      );
      // Reserve bytes in newest-first order before any downloads. Prune stale
      // or over-budget files first so even an interrupted pass stays bounded.
      var remaining = _pictureBudget;
      final pending = <(String, String, String), int>{};
      for (final row in rows) {
        final box = row['box'] as String;
        final id = row['id'] as String;
        if (!_uuid.hasMatch(box) || !_uuid.hasMatch(id)) continue;
        final sizes = (jsonDecode(row['inlineSizes'] as String) as Map)
            .cast<String, int>();
        for (final entry in sizes.entries) {
          if (!_uuid.hasMatch(entry.key) ||
              entry.value <= 0 ||
              entry.value > min(remaining, 7 * 1024 * 1024)) {
            continue;
          }
          pending[(box, id, entry.key)] = entry.value;
          remaining -= entry.value;
        }
      }
      await db.transaction((tx) async {
        if ((await _access(tx))?['images'] != 1) return;
        final saved = await tx.rawQuery(
          'SELECT box,id,file,sum(length(bytes)) AS size FROM pictures WHERE owner=? GROUP BY box,id,file',
          [owner],
        );
        final batch = tx.batch();
        for (final row in saved) {
          final key = (
            row['box'] as String,
            row['id'] as String,
            row['file'] as String,
          );
          if (pending[key] == row['size']) {
            pending.remove(key);
          } else {
            batch.delete(
              'pictures',
              where: 'owner=? AND box=? AND id=? AND file=?',
              whereArgs: [owner, key.$1, key.$2, key.$3],
            );
          }
        }
        await batch.commit(noResult: true);
      });
      for (final entry in pending.entries) {
        final (box, id, file) = entry.key;
        if (ConnectivityService.isOfflineNotifier.value ||
            await imagesEnabled() != true ||
            !authorized) {
          return;
        }
        final token = Supabase.instance.client.auth.currentSession!.accessToken;
        final request =
            http.Request(
                'GET',
                origin.resolve('/mail-api/files/$box/$id/$file?inline=1'),
              )
              ..followRedirects = false
              ..headers['authorization'] = 'Bearer $token';
        final response = await client
            .send(request)
            .timeout(const Duration(seconds: 20));
        if (response.statusCode != 200) {
          await response.stream.listen(null).cancel();
          continue;
        }
        final data = BytesBuilder(copy: false);
        await for (final chunk in response.stream.timeout(
          const Duration(seconds: 20),
        )) {
          if (data.length + chunk.length > entry.value) {
            data.clear();
            break;
          }
          data.add(chunk);
        }
        if (data.length != entry.value) continue;
        final bytes = data.takeBytes();
        // Chunk blobs so a multi-megabyte attachment fits Android CursorWindow.
        await db.transaction((tx) async {
          if ((await _access(tx))?['images'] != 1) return;
          final batch = tx.batch();
          const size = 256 * 1024;
          for (var start = 0; start < bytes.length; start += size) {
            batch.insert('pictures', {
              'owner': owner,
              'box': box,
              'id': id,
              'file': file,
              'part': start ~/ size,
              'bytes': Uint8List.sublistView(
                bytes,
                start,
                min(start + size, bytes.length),
              ),
            });
          }
          await batch.commit(noResult: true);
        });
      }
    } catch (error) {
      AppLogger.error(
        'Inline mail image sync interrupted: ${error.runtimeType}',
      );
    } finally {
      client.close();
      _downloading.remove(owner);
      if (_rescan.remove(owner) && authorized) unawaited(_downloadImages());
    }
  }

  Future<Uint8List?> picture(String box, String id, String file) async {
    if (await imagesEnabled() != true) return null;
    final rows = await (await _db).query(
      'pictures',
      columns: ['bytes'],
      where: 'owner=? AND box=? AND id=? AND file=?',
      whereArgs: [owner, box, id, file],
      orderBy: 'part',
    );
    if (rows.isEmpty || !authorized) return null;
    final bytes = BytesBuilder(copy: false);
    for (final row in rows) {
      bytes.add(row['bytes'] as Uint8List);
    }
    return bytes.takeBytes();
  }

  Future<Map<String, String>> boxes() async {
    if (!await hasLocalAccess()) return {};
    final result = await (await _db).query(
      'boxes',
      where: 'owner=?',
      whereArgs: [owner],
      orderBy: 'name',
    );
    return authorized
        ? {
            for (final row in result)
              row['box'] as String: row['name'] as String,
          }
        : {};
  }

  Future<List<String>> folders() async {
    if (!await hasLocalAccess()) return [];
    final rows = await (await _db).rawQuery(
      'SELECT DISTINCT folder FROM messages WHERE owner=? ORDER BY folder',
      [owner],
    );
    return authorized
        ? rows.map((row) => row['folder'] as String).toList()
        : [];
  }

  Future<List<MailRow>> search(
    String query, {
    String? box,
    String? folder,
    required int offset,
    required int limit,
  }) async {
    if (!await hasLocalAccess()) return [];
    final terms = _terms(query);
    final rows = await (await _db).query(
      'messages',
      columns: [
        'box',
        'id',
        'stamp',
        'sender',
        'subject',
        'folder',
        'seen',
        'files',
      ],
      where: [
        'owner=?',
        if (box != null) 'box=?',
        if (folder != null) 'folder=?',
        for (final _ in terms) 'instr(search,?)>0',
      ].join(' AND '),
      whereArgs: [owner, ?box, ?folder, ...terms],
      orderBy: 'stamp DESC, id',
      limit: limit,
      offset: offset,
    );
    return authorized ? rows : [];
  }

  Future<MailRow?> message(String box, String id) async {
    if (!await hasLocalAccess()) return null;
    final rows = await (await _db).query(
      'messages',
      columns: [
        'box',
        'id',
        'stamp',
        'sender',
        'recipients',
        'subject',
        'folder',
        'files',
        'inlineSizes',
      ],
      where: 'owner=? AND box=? AND id=?',
      whereArgs: [owner, box, id],
    );
    if (!authorized || rows.isEmpty) return null;
    // Keep individual native cursor rows below Android's CursorWindow size.
    final body = StringBuffer();
    const length = 200000;
    final db = await _db;
    for (var start = 1; authorized; start += length) {
      final part = await db.rawQuery(
        'SELECT substr(body,?,?) AS text, length(body) AS count FROM messages WHERE owner=? AND box=? AND id=?',
        [start, length, owner, box, id],
      );
      if (!authorized || part.isEmpty) return null;
      body.write(part.single['text']);
      if (start + length > (part.single['count'] as int)) break;
    }
    return authorized ? {...rows.single, 'body': body.toString()} : null;
  }
}
