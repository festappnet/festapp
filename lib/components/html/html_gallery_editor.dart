import 'package:file_picker/file_picker.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/_shared/editor_file_drop_region.dart';
import 'package:fstapp/components/images/image_upload_input.dart';
import 'package:fstapp/services/exception_handler.dart';
import 'package:fstapp/services/import_file.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:material_ui/material_ui.dart';

import 'html_gallery.dart';
import 'html_gallery_markup.dart';
import 'html_media_service.dart';
import 'html_strings.dart';

class HtmlGalleryEditor extends StatefulWidget {
  const HtmlGalleryEditor({
    super.key,
    required this.images,
    required this.media,
    required this.owner,
  });

  final List<HtmlGalleryImage> images;
  final HtmlMediaDraft media;
  final HtmlMediaOwner owner;

  @override
  State<HtmlGalleryEditor> createState() => _HtmlGalleryEditorState();
}

class _GalleryEntry {
  _GalleryEntry(this.source, this.alt);

  final String source;
  String alt;
}

class _HtmlGalleryEditorState extends State<HtmlGalleryEditor> {
  late final _entries = [
    for (final image in widget.images) _GalleryEntry(image.source, image.alt),
  ];
  static const _allowedExtensions = [...editorRasterExtensions, 'heic'];
  bool _importing = false;

  Future<void> _pickImages() => _addImages(() async {
    final files = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: _allowedExtensions,
    );
    return [
      for (final file in files)
        ImportFile(
          name: file.name,
          size: file.length,
          readBytes: file.readAsBytes,
        ),
    ];
  });

  Future<void> _addImages(Future<List<ImportFile>> Function() select) async {
    if (_importing) return;
    setState(() => _importing = true);
    try {
      await ExceptionHandler.guardVoid(
        context,
        futureFunction: () async {
          final files = await select();
          for (final file in files) {
            if (!mounted) return;
            final bytes = await ImageUploadInput.readFile(file);
            if (!mounted) return;
            final source = await widget.media.addBytes(bytes, widget.owner);
            if (!mounted) return;
            setState(() => _entries.add(_GalleryEntry(source, '')));
          }
        },
      );
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  void _move(int index, int offset) => setState(() {
    final entry = _entries.removeAt(index);
    _entries.insert(index + offset, entry);
  });

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_importing,
    child: AppAlertDialog(
      dismissible: !_importing,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      onClose: () => Navigator.pop(context),
      title: Text(HtmlStrings.gallery),
      scrollable: true,
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var index = 0; index < _entries.length; index++)
              Padding(
                key: ObjectKey(_entries[index]),
                padding: const EdgeInsets.only(bottom: 12),
                child: _imageRow(index),
              ),
            SizedBox(
              width: double.infinity,
              height: 96,
              child: EditorFileDropRegion.multiple(
                enabled: !_importing,
                active: true,
                hint: HtmlStrings.dropGalleryImages,
                allowedExtensions: _allowedExtensions,
                onFilesDropped: (files) => _addImages(() async => files),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border.all(
                      color: Theme.of(context).colorScheme.outlineVariant,
                    ),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      OutlinedButton.icon(
                        onPressed: _importing ? null : _pickImages,
                        icon: const Icon(Icons.add_photo_alternate_outlined),
                        label: Text(HtmlStrings.addGalleryImages),
                      ),
                      Text(
                        HtmlStrings.dropGalleryImages,
                        style: Theme.of(context).textTheme.bodySmall,
                        textAlign: TextAlign.center,
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (_importing) const LinearProgressIndicator(),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _importing ? null : () => Navigator.pop(context),
          child: Text(CommonStrings.cancel),
        ),
        FilledButton(
          onPressed: _importing || (_entries.isEmpty && widget.images.isEmpty)
              ? null
              : () => Navigator.pop(context, [
                  for (final entry in _entries)
                    HtmlGalleryImage(entry.source, alt: entry.alt.trim()),
                ]),
          child: Text(CommonStrings.save),
        ),
      ],
    ),
  );

  Widget _imageRow(int index) {
    final entry = _entries[index];
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: Semantics(
                  image: true,
                  excludeSemantics: true,
                  label: HtmlStrings.galleryImage(index + 1, _entries.length),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: SizedBox(
                      width: 64,
                      height: 48,
                      child: HtmlGalleryPicture(
                        image: HtmlGalleryImage(entry.source),
                        previewBytes: widget.media.previewBytes,
                        fit: BoxFit.cover,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            IconButton(
              tooltip: HtmlStrings.moveUp,
              onPressed: _importing || index == 0
                  ? null
                  : () => _move(index, -1),
              icon: const Icon(Icons.arrow_upward),
            ),
            IconButton(
              tooltip: HtmlStrings.moveDown,
              onPressed: _importing || index + 1 == _entries.length
                  ? null
                  : () => _move(index, 1),
              icon: const Icon(Icons.arrow_downward),
            ),
            IconButton(
              tooltip: CommonStrings.delete,
              onPressed: _importing
                  ? null
                  : () => setState(() => _entries.removeAt(index)),
              icon: const Icon(Icons.delete_outline),
            ),
          ],
        ),
        TextFormField(
          initialValue: entry.alt,
          enabled: !_importing,
          decoration: InputDecoration(labelText: HtmlStrings.galleryAltText),
          onChanged: (value) => entry.alt = value,
        ),
      ],
    );
  }
}
