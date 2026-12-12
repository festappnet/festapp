import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as parser;

class HtmlGalleryImage {
  const HtmlGalleryImage(this.source, {this.alt = ''});

  final String source;
  final String alt;
}

class HtmlGallery {
  static const cssClass = 'html-image-gallery';

  static bool matches(dom.Element element) =>
      element.localName == 'figure' && element.classes.contains(cssClass);

  static List<HtmlGalleryImage> read(dom.Element element) => [
    for (final image in element.children)
      if (image.localName == 'img' &&
          (image.attributes['src'] ?? '').isNotEmpty)
        HtmlGalleryImage(
          image.attributes['src']!,
          alt: image.attributes['alt'] ?? '',
        ),
  ];

  static List<HtmlGalleryImage>? parse(String html) {
    final children = parser.parseFragment(html).children;
    return children.length == 1 && matches(children.single)
        ? read(children.single)
        : null;
  }

  static String encode(List<HtmlGalleryImage> images) {
    final figure = dom.Element.tag('figure')..classes.add(cssClass);
    for (final image in images) {
      figure.append(
        dom.Element.tag('img')
          ..attributes['src'] = image.source
          ..attributes['alt'] = image.alt,
      );
    }
    return figure.outerHtml;
  }
}
