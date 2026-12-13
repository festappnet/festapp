import 'package:easy_localization/easy_localization.dart';

/// Localized strings for the HTML editor.
class HtmlStrings {
  static String get moveUp => 'HtmlEditor.moveUp'.tr();
  static String get moveDown => 'HtmlEditor.moveDown'.tr();
  static String get bold => 'HtmlEditor.bold'.tr();
  static String get italic => 'HtmlEditor.italic'.tr();
  static String get underline => 'HtmlEditor.underline'.tr();
  static String get strike => 'HtmlEditor.strike'.tr();
  static String get removeLink => 'HtmlEditor.removeLink'.tr();
  static String get link => 'HtmlEditor.link'.tr();
  static String get image => 'HtmlEditor.image'.tr();
  static String get gallery => 'HtmlEditor.gallery'.tr();
  static String get insertGallery => 'HtmlEditor.insertGallery'.tr();
  static String get editGallery => 'HtmlEditor.editGallery'.tr();
  static String get addGalleryImages => 'HtmlEditor.addGalleryImages'.tr();
  static String get dropGalleryImages => 'HtmlEditor.dropGalleryImages'.tr();
  static String get galleryAltText => 'HtmlEditor.galleryAltText'.tr();
  static String get previousImage => 'HtmlEditor.previousImage'.tr();
  static String get nextImage => 'HtmlEditor.nextImage'.tr();
  static String galleryImage(int current, int total) => 'HtmlEditor.galleryImage'
      .tr(namedArgs: {'current': '$current', 'total': '$total'});
  static String get paste => 'HtmlEditor.paste'.tr();
  static String get undo => 'HtmlEditor.undo'.tr();
  static String get redo => 'HtmlEditor.redo'.tr();
  static String get heading2 => 'HtmlEditor.heading2'.tr();
  static String get heading3 => 'HtmlEditor.heading3'.tr();
  static String get orderedList => 'HtmlEditor.orderedList'.tr();
  static String get bulletList => 'HtmlEditor.bulletList'.tr();
  static String get indent => 'HtmlEditor.indent'.tr();
  static String get outdent => 'HtmlEditor.outdent'.tr();
  static String get alignLeft => 'HtmlEditor.alignLeft'.tr();
  static String get alignCenter => 'HtmlEditor.alignCenter'.tr();
  static String get alignRight => 'HtmlEditor.alignRight'.tr();
  static String get expand => 'HtmlEditor.expand'.tr();
  static String get collapse => 'HtmlEditor.collapse'.tr();
  static String get editHtml => 'HtmlEditor.editHtml'.tr();
  static String get htmlSource => 'HtmlEditor.htmlSource'.tr();
  static String get imageUrl => 'HtmlEditor.imageUrl'.tr();
  static String get discardDraft => 'HtmlEditor.discardDraft'.tr();
  static String get unknownPublish => 'HtmlEditor.unknownPublish'.tr();
  static String get unknownUpload => 'HtmlEditor.unknownUpload'.tr();
  static String get retryUpload => 'HtmlEditor.retryUpload'.tr();
  static String get importFailed => 'HtmlEditor.importFailed'.tr();
}
