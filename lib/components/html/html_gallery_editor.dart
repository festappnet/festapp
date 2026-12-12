import 'package:file_picker/file_picker.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/services/exception_handler.dart';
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
  bool _picking = false;

  Future<void> _addImages() async {
    setState(() => _picking = true);
    try {
      await ExceptionHandler.guardVoid(
        context,
        futureFunction: () async {
          final files = await FilePicker.pickFiles(
            type: FileType.custom,
            allowedExtensions: ['png', 'jpg', 'jpeg', 'webp', 'gif', 'heic'],
          );
          for (final file in files) {
            if (!mounted) return;
            final size = await file.length();
            if (size != null && size > HtmlMediaDraft.maxImageBytes) {
              throw StateError('Image exceeds the upload limit');
            }
            final source = await widget.media.addBytes(
              await file.readAsBytes(),
              widget.owner,
            );
            if (!mounted) return;
            setState(() => _entries.add(_GalleryEntry(source, '')));
          }
        },
      );
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  void _move(int index, int offset) => setState(() {
    final entry = _entries.removeAt(index);
    _entries.insert(index + offset, entry);
  });

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_picking,
    child: AppAlertDialog(
      dismissible: !_picking,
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
            OutlinedButton.icon(
              onPressed: _picking ? null : _addImages,
              icon: const Icon(Icons.add_photo_alternate_outlined),
              label: Text(HtmlStrings.addGalleryImages),
            ),
            if (_picking) const LinearProgressIndicator(),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _picking ? null : () => Navigator.pop(context),
          child: Text(CommonStrings.cancel),
        ),
        FilledButton(
          onPressed: _picking || (_entries.isEmpty && widget.images.isEmpty)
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
              onPressed: _picking || index == 0 ? null : () => _move(index, -1),
              icon: const Icon(Icons.arrow_upward),
            ),
            IconButton(
              tooltip: HtmlStrings.moveDown,
              onPressed: _picking || index + 1 == _entries.length
                  ? null
                  : () => _move(index, 1),
              icon: const Icon(Icons.arrow_downward),
            ),
            IconButton(
              tooltip: CommonStrings.delete,
              onPressed: _picking
                  ? null
                  : () => setState(() => _entries.removeAt(index)),
              icon: const Icon(Icons.delete_outline),
            ),
          ],
        ),
        TextFormField(
          initialValue: entry.alt,
          enabled: !_picking,
          decoration: InputDecoration(labelText: HtmlStrings.galleryAltText),
          onChanged: (value) => entry.alt = value,
        ),
      ],
    );
  }
}
