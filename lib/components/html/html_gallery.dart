import 'package:cached_network_image/cached_network_image.dart';
import 'package:cached_network_image_platform_interface/cached_network_image_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:material_ui/material_ui.dart';

import 'html_gallery_markup.dart';
import 'html_image_preview.dart';
import 'html_strings.dart';

class HtmlGalleryStrip extends StatelessWidget {
  const HtmlGalleryStrip({super.key, required this.images, this.previewBytes});

  final List<HtmlGalleryImage> images;
  final Uint8List? Function(String)? previewBytes;

  @override
  Widget build(BuildContext context) {
    if (images.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (var index = 0; index < images.length; index++)
            Semantics(
              button: true,
              label: images[index].alt.isEmpty
                  ? HtmlStrings.galleryImage(index + 1, images.length)
                  : images[index].alt,
              child: InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => showDialog<void>(
                  context: context,
                  builder: (_) => _GalleryViewer(
                    images: images,
                    initialIndex: index,
                    previewBytes: previewBytes,
                  ),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: SizedBox(
                    width: 88,
                    height: 72,
                    child: ExcludeSemantics(
                      child: HtmlGalleryPicture(
                        image: images[index],
                        previewBytes: previewBytes,
                        fit: BoxFit.cover,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class HtmlGalleryPicture extends StatelessWidget {
  const HtmlGalleryPicture({
    super.key,
    required this.image,
    this.previewBytes,
    this.fit = BoxFit.contain,
  });

  final HtmlGalleryImage image;
  final Uint8List? Function(String)? previewBytes;
  final BoxFit fit;

  @override
  Widget build(BuildContext context) {
    final source = image.source;
    final bytes =
        previewBytes?.call(source) ??
        Uri.tryParse(source)?.data?.contentAsBytes();
    if (bytes != null) return HtmlImagePreview(bytes, fit: fit);
    return CachedNetworkImage(
      imageUrl: source,
      imageRenderMethodForWeb: ImageRenderMethodForWeb.HttpGet,
      fit: fit,
      errorWidget: (_, _, _) =>
          const Center(child: Icon(Icons.broken_image_outlined)),
    );
  }
}

class _GalleryViewer extends StatefulWidget {
  const _GalleryViewer({
    required this.images,
    required this.initialIndex,
    this.previewBytes,
  });

  final List<HtmlGalleryImage> images;
  final int initialIndex;
  final Uint8List? Function(String)? previewBytes;

  @override
  State<_GalleryViewer> createState() => _GalleryViewerState();
}

class _GalleryViewerState extends State<_GalleryViewer> {
  late final _pages = PageController(initialPage: widget.initialIndex);
  late int _index = widget.initialIndex;

  void _move(int offset) {
    final next = _index + offset;
    if (next < 0 || next >= widget.images.length) return;
    _pages.animateToPage(
      next,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
    );
  }

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    onKeyEvent: (_, event) {
      if (event is! KeyDownEvent) return KeyEventResult.ignored;
      if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
        _move(-1);
      } else if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
        _move(1);
      } else {
        return KeyEventResult.ignored;
      }
      return KeyEventResult.handled;
    },
    child: AppDialog(
      constraints: const BoxConstraints(maxWidth: 850),
      insetPadding: const EdgeInsets.all(12),
      child: SizedBox(
        width: 850,
        height: MediaQuery.sizeOf(context).height * .9,
        child: Column(
          children: [
            AppDialogHeader(title: Text(HtmlStrings.gallery)),
            Expanded(
              child: PageView.builder(
                controller: _pages,
                allowImplicitScrolling: true,
                itemCount: widget.images.length,
                onPageChanged: (index) => setState(() => _index = index),
                itemBuilder: (_, index) => Semantics(
                  image: true,
                  excludeSemantics: true,
                  label: widget.images[index].alt.isEmpty
                      ? HtmlStrings.galleryImage(
                          index + 1,
                          widget.images.length,
                        )
                      : widget.images[index].alt,
                  child: HtmlGalleryPicture(
                    image: widget.images[index],
                    previewBytes: widget.previewBytes,
                  ),
                ),
              ),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  tooltip: HtmlStrings.previousImage,
                  onPressed: _index > 0 ? () => _move(-1) : null,
                  icon: const Icon(Icons.chevron_left),
                ),
                Flexible(
                  child: Semantics(
                    liveRegion: true,
                    excludeSemantics: true,
                    label: HtmlStrings.galleryImage(
                      _index + 1,
                      widget.images.length,
                    ),
                    child: Text('${_index + 1} / ${widget.images.length}'),
                  ),
                ),
                IconButton(
                  tooltip: HtmlStrings.nextImage,
                  onPressed: _index + 1 < widget.images.length
                      ? () => _move(1)
                      : null,
                  icon: const Icon(Icons.chevron_right),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
