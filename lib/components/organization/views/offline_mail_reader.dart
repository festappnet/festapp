import 'dart:async';
import 'dart:convert';

import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/services/locale_date_time.dart';
import 'package:fstapp/services/offline_mail.dart';
import 'package:material_ui/material_ui.dart';

class OfflineMailReader extends StatefulWidget {
  const OfflineMailReader({
    super.key,
    required this.mail,
    required this.copy,
    this.mailboxId,
    this.messageId,
    required this.onExit,
  });
  final OfflineMail mail;
  final Map<String, String> copy;
  final String? mailboxId;
  final String? messageId;
  final VoidCallback onExit;

  @override
  State<OfflineMailReader> createState() => OfflineMailReaderState();
}

class OfflineMailReaderState extends State<OfflineMailReader> {
  final _query = TextEditingController();
  final _scroll = ScrollController(keepScrollOffset: false);
  final _rows = <MailRow>[];
  static const _page = 50;
  Timer? _debounce;
  int _revision = 0, _opening = 0;
  bool _loading = true, _more = true, _failed = false;
  Map<String, String> _boxes = {};
  List<String> _folders = [];
  String? _box, _folder;
  MailRow? _selected;
  bool? _offlineImages;
  double _position = 0;
  Map<String, String> get copy => widget.copy;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() {
      if (_scroll.position.extentAfter < 300 && !_loading && _more) {
        unawaited(_load());
      }
    });
    unawaited(_init());
  }

  Future<void> _init() async {
    try {
      final boxes = await widget.mail.boxes();
      final folders = await widget.mail.folders();
      final offlineImages = await widget.mail.imagesEnabled();
      if (!mounted) return;
      _boxes = boxes;
      _folders = folders;
      _offlineImages = offlineImages;
      await _load(reset: true);
      if (mounted && widget.mailboxId != null && widget.messageId != null) {
        await _open(widget.mailboxId!, widget.messageId!);
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _failed = true;
          _loading = false;
        });
      }
    }
  }

  Future<void> _load({bool reset = false}) async {
    final revision = ++_revision;

    setState(() {
      _loading = true;
      _failed = false;
      if (reset) _rows.clear();
    });
    if (reset && _scroll.hasClients) _scroll.jumpTo(0);
    try {
      final rows = await widget.mail.search(
        _query.text,
        box: _box,
        folder: _folder,
        offset: _rows.length,
        limit: _page,
      );
      if (!mounted || revision != _revision) return;
      setState(() {
        _rows.addAll(rows);
        _more = rows.length == _page;
        _loading = false;
      });
    } catch (_) {
      if (mounted && revision == _revision) {
        setState(() {
          _failed = true;
          _loading = false;
          _more = false;
        });
      }
    }
  }

  Future<void> _open(String box, String id) async {
    final current = _revision;
    final opening = ++_opening;
    try {
      final row = await widget.mail.message(box, id);
      if (!mounted || current != _revision || opening != _opening) return;
      if (row != null) {
        _position = _scroll.hasClients ? _scroll.offset : 0;
        FocusScope.of(context).unfocus();
        setState(() => _selected = row);
        return;
      }
    } catch (_) {
      if (!mounted) return;
    }
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(copy['unavailable']!)));
  }

  bool back() {
    if (_selected == null) return false;
    setState(() => _selected = null);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) {
        _scroll.jumpTo(_position.clamp(0.0, _scroll.position.maxScrollExtent));
      }
    });
    return true;
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _query.dispose();
    _scroll.dispose();
    super.dispose();
  }

  String _date(MailRow row) => LocaleDateTime.instant(
    DateTime.fromMicrosecondsSinceEpoch(row['stamp'] as int),
    context.locale.languageCode,
  );
  String _subject(MailRow row) =>
      row['subject'] == '' ? copy['noSubject']! : row['subject'] as String;
  String _label(Object? folder) => switch (folder) {
    'inbox' ||
    'sent' ||
    'drafts' ||
    'spam' ||
    'archive' ||
    'trash' ||
    'outbox' => copy[folder]!,
    _ => folder.toString(),
  };

  Future<void> _changeOfflineImages(bool enabled) async {
    try {
      await widget.mail.setImages(enabled);
      final current = await widget.mail.imagesEnabled();
      if (mounted) setState(() => _offlineImages = current);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(copy['unavailable']!)));
      }
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Row(
        children: [
          BackButton(
            onPressed: () {
              if (!back()) widget.onExit();
            },
          ),
          Expanded(
            child: Text(
              copy['title']!,
              style: Theme.of(context).textTheme.titleLarge,
            ),
          ),
          if (_offlineImages case final enabled?)
            PopupMenuButton<bool>(
              onSelected: _changeOfflineImages,
              itemBuilder: (_) => [
                CheckedPopupMenuItem(
                  checked: enabled,
                  value: !enabled,
                  child: Text(copy['offlineImages']!),
                ),
              ],
            ),
        ],
      ),
      Expanded(child: _selected == null ? _list() : _reader(_selected!)),
    ],
  );

  Widget _filter(
    String? value,
    String title,
    Map<String, String> options,
    ValueChanged<String?> change,
  ) => Expanded(
    child: DropdownButton<String>(
      value: value ?? '',
      isExpanded: true,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      items: [
        DropdownMenuItem(
          value: '',
          child: Text(title, overflow: TextOverflow.ellipsis),
        ),
        for (final option in options.entries)
          DropdownMenuItem(
            value: option.key,
            child: Text(option.value, overflow: TextOverflow.ellipsis),
          ),
      ],
      onChanged: (key) {
        change(key == '' ? null : key);
        unawaited(_load(reset: true));
      },
    ),
  );

  Widget _list() => Column(
    children: [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: TextField(
          controller: _query,
          textInputAction: TextInputAction.search,
          decoration: InputDecoration(
            prefixIcon: const Icon(Icons.search),
            hintText: copy['search'],
            helperText: copy['offlineScope'],
            helperMaxLines: 3,
            suffixIcon: _query.text.isEmpty
                ? null
                : IconButton(
                    icon: const Icon(Icons.clear),
                    onPressed: () {
                      _debounce?.cancel();
                      _query.clear();
                      unawaited(_load(reset: true));
                    },
                  ),
          ),
          onChanged: (_) {
            _debounce?.cancel();
            setState(() {
              _revision++;
              _loading = true;
            });
            _debounce = Timer(
              const Duration(milliseconds: 200),
              () => _load(reset: true),
            );
          },
        ),
      ),
      Row(
        children: [
          if (_boxes.length > 1)
            _filter(
              _box,
              copy['allMailboxes']!,
              _boxes,
              (value) => _box = value,
            ),
          _filter(_folder, copy['allFolders']!, {
            for (final folder in _folders) folder: _label(folder),
          }, (value) => _folder = value),
        ],
      ),
      if (_loading) const LinearProgressIndicator(),
      Expanded(
        child: _rows.isEmpty
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    _loading
                        ? ''
                        : copy[_failed
                              ? 'unavailable'
                              : _folders.isEmpty
                              ? 'offlineEmpty'
                              : 'noResults']!,
                    textAlign: TextAlign.center,
                  ),
                ),
              )
            : ListView.builder(
                controller: _scroll,
                itemCount: _rows.length,
                itemBuilder: (context, index) {
                  final row = _rows[index];
                  return ListTile(
                    title: Text(
                      _subject(row),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: row['seen'] == 0
                            ? FontWeight.bold
                            : FontWeight.normal,
                      ),
                    ),
                    subtitle: Text(
                      [
                            row['sender'],
                            if (_boxes.length > 1) _boxes[row['box']],
                            _label(row['folder']),
                            _date(row),
                          ]
                          .whereType<String>()
                          .where((s) => s.isNotEmpty)
                          .join(' · '),
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: row['files'] == ''
                        ? null
                        : const Icon(Icons.attach_file),
                    onTap: () =>
                        _open(row['box'] as String, row['id'] as String),
                  );
                },
              ),
      ),
    ],
  );

  Widget _reader(MailRow row) => ListView(
    padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
    children: [
      SelectableText(
        _subject(row),
        style: Theme.of(context).textTheme.titleLarge,
      ),
      const SizedBox(height: 8),
      SelectableText(
        [
          row['sender'],
          if (row['recipients'] != '') '→ ${row['recipients']}',
          _boxes[row['box']],
          _date(row),
        ].whereType<String>().where((s) => s.isNotEmpty).join('\n'),
      ),
      const Divider(height: 28),
      SelectableText(row['body'] as String),
      if (row['files'] != '')
        ListTile(
          leading: const Icon(Icons.attach_file),
          title: Text(row['files'] as String),
        ),
      for (final file in (jsonDecode(
        row['inlineSizes'] as String,
      ) as Map).keys.cast<String>())
        FutureBuilder(
          future: widget.mail.picture(
            row['box'] as String,
            row['id'] as String,
            file,
          ),
          builder: (context, snapshot) => snapshot.data == null
              ? const SizedBox.shrink()
              : Image.memory(
                  snapshot.data!,
                  cacheWidth: 1200,
                  fit: BoxFit.contain,
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                ),
        ),
    ],
  );
}
