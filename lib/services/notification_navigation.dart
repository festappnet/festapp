import 'dart:async';

import 'package:auto_route/auto_route.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/app_router.dart';
import 'package:fstapp/components/cleaning/cleaning_page.dart';
import 'package:fstapp/components/navigation/retained_draft_guard.dart';
import 'package:fstapp/components/navigation/root_route_navigation.dart';
import 'package:fstapp/components/news/news_page.dart';
import 'package:fstapp/services/app_logger.dart';

sealed class NotificationDestination {
  const NotificationDestination();

  static NotificationDestination? parse(
    Map<String, dynamic>? data, {
    String? actionId,
  }) {
    if (data?['kind'] == 'webmail_incoming') {
      return WebmailPushDestination.parse(data!, actionId: actionId);
    }
    return OccasionPushDestination.parse(data);
  }
}

class OccasionPushDestination extends NotificationDestination {
  const OccasionPushDestination._(this.occasion, this.page);

  final String? occasion;
  final String page;

  static final _occasionSlug = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_-]*$');

  static OccasionPushDestination? parse(Map<String, dynamic>? data) {
    final kind = data?['kind'];
    if (kind == null) {
      // Notifications already delivered by older servers have no native data.
      return const OccasionPushDestination._(null, NewsPage.ROUTE);
    }
    if (kind != 'occasion_navigation') return null;
    final occasion = data?['occasion'];
    final page = data?['path'];
    if (occasion is! String ||
        !_occasionSlug.hasMatch(occasion) ||
        page is! String ||
        (page != NewsPage.ROUTE && page != CleaningPage.ROUTE)) {
      return null;
    }
    return OccasionPushDestination._(occasion, page);
  }

  String pathFor(String resolvedOccasion) => '/$resolvedOccasion/$page';
}

class WebmailPushDestination extends NotificationDestination {
  const WebmailPushDestination(
    this.organization,
    this.recipient,
    this.mailbox,
    this.message, {
    required this.reply,
  });

  final int organization;
  final String recipient;
  final String mailbox;
  final String message;
  final bool reply;

  static final _id = RegExp(r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$');

  static WebmailPushDestination? parse(
    Map<String, dynamic> data, {
    String? actionId,
  }) {
    final organization = data['organization'];
    final recipient = data['recipient'];
    final mailbox = data['mailbox'];
    final message = data['message'];
    if (data['kind'] != 'webmail_incoming' ||
        organization is! int ||
        organization <= 0 ||
        recipient is! String ||
        !_id.hasMatch(recipient) ||
        mailbox is! String ||
        !_id.hasMatch(mailbox) ||
        message is! String ||
        !_id.hasMatch(message)) {
      return null;
    }
    return WebmailPushDestination(
      organization,
      recipient,
      mailbox,
      message,
      reply: actionId == 'webmail_reply',
    );
  }
}

Future<void> openOccasionNotification(
  StackRouter router,
  OccasionPushDestination destination, {
  required String? currentOccasion,
  required Future<String?> Function(String) loadOccasion,
}) async {
  final navigator = router.navigatorKey.currentState;
  final occasion =
      destination.occasion ?? currentOccasion ?? AppConfig.forceOccasionLink;
  if (navigator == null || occasion == null) return;

  final requestedPath = destination.pathFor(occasion);
  if (router.currentPath == requestedPath && currentOccasion == occasion)
    return;
  if (!await RetainedDraftGuard.instance.confirmPath(
        router,
        Uri.parse(requestedPath),
      ) ||
      !navigator.mounted) {
    return;
  }

  if (occasion != currentOccasion) {
    final resolved = await loadOccasion(occasion);
    if (!navigator.mounted || resolved == null) return;
    // Public pages share the active occasion context. Discard pages that still
    // refer to the previous occasion when changing that context.
    await router.replaceAll(
      [
        if (destination.page == CleaningPage.ROUTE)
          rootRouteForPath(router, AppRouter.getOccasionLandingPath(resolved)),
        rootRouteForPath(router, destination.pathFor(resolved)),
      ],
      updateExistingRoutes: false,
    );
    return;
  }
  final matches = router.matcher.match(
    requestedPath,
    includePrefixMatches: false,
  );
  if (matches != null) await router.navigateAll(matches);
}

/// OneSignal can deliver a cold-start click before the router has any pages.
class NotificationNavigation {
  Future<void> Function(NotificationDestination)? _open;
  NotificationDestination? _pending;
  bool _opening = false;

  void capture(Map<String, dynamic>? data, {String? actionId}) {
    final destination = NotificationDestination.parse(data, actionId: actionId);
    if (destination == null) return;
    _pending = destination;
    unawaited(_drain());
  }

  void attach(Future<void> Function(NotificationDestination) open) {
    _open = open;
    unawaited(_drain());
  }

  void detach() => _open = null;

  Future<void> _drain() async {
    if (_opening) return;
    _opening = true;
    try {
      while (_open != null && _pending != null) {
        final destination = _pending!;
        _pending = null;
        try {
          await _open!(destination);
        } catch (_) {
          AppLogger.error('Could not open the notification destination');
        }
      }
    } finally {
      _opening = false;
    }
  }
}
