import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:easy_localization/easy_localization.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/organization/db_organizations.dart';
import 'package:fstapp/data_services/auth_refresh_recovery.dart';
import 'package:fstapp/data_services/auth_service.dart';
import 'package:fstapp/services/webmail_color_mode.dart';
import 'package:fstapp/services/webmail_session.dart';
import 'package:fstapp/theme_config.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

class MobileWebmailPage extends StatefulWidget {
  const MobileWebmailPage({
    required this.organization,
    required this.platform,
    required this.userId,
    required this.copy,
    this.mailboxId,
    this.messageId,
    this.reply = false,
    super.key,
  });

  final int organization;
  final String platform;
  final String userId;
  final Map<String, String> copy;
  final String? mailboxId;
  final String? messageId;
  final bool reply;

  @override
  State<MobileWebmailPage> createState() => _MobileWebmailPageState();
}

class _MobileWebmailPageState extends State<MobileWebmailPage>
    with WidgetsBindingObserver {
  static final _id = RegExp(r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$');
  static const _maxDownloadBytes = 25 * 1024 * 1024;
  final _auth = Supabase.instance.client.auth;
  late final _sessionId = webmailSessionId(_auth.currentSession);
  late final StreamSubscription<AuthState> _login;
  final _http = http.Client();
  WebViewController? _controller;
  WebmailDocumentScope? _document;
  Timer? _retryTimer;
  bool _opening = false;
  bool _documentResponded = false;
  bool _failed = false;
  bool _downloading = false;
  String _colorMode = 'auto';

  bool get _sameSession =>
      mounted &&
      _sessionId != null &&
      _auth.currentUser?.id == widget.userId &&
      webmailSessionId(_auth.currentSession) == _sessionId;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _login = _auth.onAuthStateChange.listen(
      (_) {
        if (!_sameSession) _closeDocument();
      },
      onError: (Object error) {
        if (!_sameSession || isTerminalAuthRefreshError(error)) {
          _closeDocument();
        }
      },
    );
    unawaited(_open());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _colorMode = webmailColorMode(context);
  }

  Future<bool> _hasMailbox() => DbOrganizations.hasWebmailMailbox(
    widget.organization,
    mobilePlatform: widget.platform,
  ).timeout(const Duration(seconds: 10));

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    final controller = _controller;
    if (controller != null) {
      unawaited(_recheck(controller));
    } else if (_retryTimer != null) {
      unawaited(_open());
    }
  }

  Future<void> _recheck(WebViewController controller) async {
    if (!_sameSession) return _closeDocument();
    final scope = _document;
    if (scope == null) return;
    try {
      final url = await controller.currentUrl();
      if (!_sameSession || _controller != controller) return;
      if (url != null && scope.accepts(url)) {
        final locations = jsonEncode(scope.locations);
        await controller.runJavaScript('''
          if (window === window.top &&
              $locations.includes(window.location.href.split('#', 1)[0])) {
            window.dispatchEvent(new Event('festapp-mail:mobile-resume'));
          }
        ''');
      }
    } on PlatformException {
      // The WebView may still be resuming. The page also listens for visibility.
    }
    try {
      final allowed = await _freshSession() != null && await _hasMailbox();
      if (_controller == controller && !allowed) _closeDocument();
    } on PostgrestException catch (error) {
      if (_controller == controller && error.code == '42501') _closeDocument();
    } catch (_) {
      // The embedded page verifies the session again after a temporary outage.
    }
  }

  Future<void> _open() async {
    if (!mounted || _opening || _controller != null) return;
    _retryTimer?.cancel();
    _retryTimer = null;
    _opening = true;
    setState(() => _failed = false);
    try {
      final origin = Uri.tryParse(AppConfig.webmailOrigin);
      if (!_sameSession ||
          !AppConfig.webmailEnabled ||
          widget.organization !=
              AppConfig.backendActivationCanonicalOrganizationId ||
          origin == null ||
          origin.scheme != 'https' ||
          origin.host.isEmpty ||
          origin.toString() != origin.origin) {
        return _closeDocument();
      }
      if (await _freshSession() == null ||
          !await _hasMailbox() ||
          !mounted ||
          !_sameSession) {
        return _closeDocument();
      }
      final document = origin.replace(
        path: '/',
        queryParameters: {
          'festapp': '1',
          'mobile': widget.platform,
          'organization': widget.organization.toString(),
          'theme': _colorMode,
          'language': context.locale.languageCode,
          if (widget.mailboxId != null) 'mailbox': widget.mailboxId!,
          if (widget.messageId != null) 'message': widget.messageId!,
          if (widget.reply &&
              widget.mailboxId != null &&
              widget.messageId != null)
            'action': 'reply',
        },
      );
      final scope = WebmailDocumentScope(document);
      final controller = WebViewController();
      await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
      await controller.setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) {
            if (scope.accepts(request.url) ||
                (!request.isMainFrame &&
                    (request.url == 'about:srcdoc' ||
                        request.url == 'about:blank'))) {
              return NavigationDecision.navigate;
            }
            return NavigationDecision.prevent;
          },
          onPageStarted: (url) {
            if (controller == _controller && !scope.accepts(url)) {
              _closeDocument();
            }
          },
          onWebResourceError: (error) {
            if (controller == _controller && error.isForMainFrame == true) {
              _retryOpen();
            }
          },
          onHttpError: (error) {
            final url = error.request?.uri;
            if (controller == _controller &&
                url != null &&
                scope.accepts(url.toString())) {
              final status = error.response?.statusCode;
              if (status == null ||
                  status == 408 ||
                  status == 429 ||
                  status >= 500) {
                _retryOpen();
              } else {
                _closeDocument();
              }
            }
          },
        ),
      );
      await controller.addJavaScriptChannel(
        'FestappMobileMail',
        onMessageReceived: (message) =>
            unawaited(_handle(controller, message.message)),
      );
      final android = controller.platform;
      if (android is AndroidWebViewController) {
        await android.setAllowFileAccess(false);
        await android.setOnShowFileSelector(_pickFiles);
      }
      if (!_sameSession) return _closeDocument();
      setState(() {
        _controller = controller;
        _document = scope;
        _documentResponded = false;
      });
      await controller.loadRequest(document);
    } on PostgrestException catch (error) {
      if (error.code == '42501') {
        _closeDocument();
      } else {
        _retryOpen();
      }
    } catch (_) {
      _retryOpen();
    } finally {
      _opening = false;
    }
  }

  Future<List<String>> _pickFiles(FileSelectorParams params) async {
    if (!_sameSession || _controller == null) return [];
    try {
      final files = params.mode == FileSelectorMode.openMultiple
          ? await FilePicker.pickFiles()
          : [?await FilePicker.pickFile()];
      if (!_sameSession || _controller == null) return [];
      return files.map((file) => file.uri.toString()).toList();
    } catch (_) {
      return [];
    }
  }

  void _closeDocument() {
    if (!mounted) return;
    _retryTimer?.cancel();
    _retryTimer = null;
    setState(() {
      _controller = null;
      _document = null;
      _failed = true;
    });
  }

  void _retryOpen() {
    if (!_sameSession) return _closeDocument();
    setState(() {
      _controller = null;
      _document = null;
      _failed = false;
    });
    _retryTimer?.cancel();
    _retryTimer = Timer(const Duration(seconds: 5), () {
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        unawaited(_open());
      }
    });
  }

  Future<bool> _goBackInWebview() async {
    final controller = _controller;
    if (controller == null || !_sameSession) return true;
    try {
      final hasHistory = await controller.canGoBack();
      if (!_sameSession || _controller != controller) return true;
      if (!hasHistory) return false;
      await controller.goBack();
    } on PlatformException {
      return !_sameSession || _controller != controller;
    }
    return true;
  }

  Future<Session?> _freshSession() async {
    if (!_sameSession) return null;
    if (_auth.currentSession?.isExpired == true) {
      await AuthService.refreshSession().timeout(const Duration(seconds: 5));
    }
    final session = _auth.currentSession;
    if (!_sameSession ||
        session == null ||
        session.expiresAt == null ||
        session.isExpired) {
      return null;
    }
    return session;
  }

  Future<void> _handle(WebViewController controller, String message) async {
    if (message.length > 8192 || !_sameSession || controller != _controller) {
      return;
    }
    try {
      final scope = _document;
      final url = await controller.currentUrl();
      if (scope == null ||
          url == null ||
          !scope.accepts(url) ||
          !_sameSession ||
          controller != _controller) {
        return;
      }
      final data = jsonDecode(message);
      if (data is! Map<String, dynamic>) return;
      switch (data['type']) {
        case 'token':
          final nonce = data['nonce'];
          if (nonce is! String || !_id.hasMatch(nonce)) return;
          final session = await _freshSession();
          if (session == null || controller != _controller) return;
          final response = jsonEncode({
            'nonce': nonce,
            'accessToken': session.accessToken,
            'colorMode': _colorMode,
          });
          // Evaluate only in the trusted main document. A channel message may
          // come from an iframe, so never return credentials to the caller.
          final locations = jsonEncode(scope.locations);
          await controller.runJavaScript('''
            if (window === window.top &&
                $locations.includes(window.location.href.split('#', 1)[0])) {
              window.dispatchEvent(new CustomEvent('festapp-mail:mobile-token', { detail: $response }));
            }
          ''');
          if (!_documentResponded &&
              _sameSession &&
              controller == _controller) {
            setState(() => _documentResponded = true);
          }
        case 'link':
          final href = data['href'];
          final url = href is String ? Uri.tryParse(href) : null;
          if (url != null &&
              (((url.scheme == 'https' || url.scheme == 'http') &&
                      url.host.isNotEmpty &&
                      url.userInfo.isEmpty) ||
                  url.scheme == 'mailto')) {
            await _openExternalLink(controller, url);
          }
        case 'download':
          await _download(controller, scope.entry, data);
        case 'close':
          if (mounted && ModalRoute.of(context)?.isCurrent == true) {
            Navigator.of(context).pop();
          }
      }
    } catch (_) {
      // A stale document can disappear while a channel request is in flight.
    }
  }

  Future<void> _openExternalLink(WebViewController controller, Uri url) async {
    try {
      if (await launchUrl(url, mode: LaunchMode.externalApplication)) return;
    } catch (_) {
      // The platform may reject a link if no app can open it.
    }
    if (mounted && _sameSession && controller == _controller) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(widget.copy['openLinkFailed']!)));
    }
  }

  Future<void> _download(
    WebViewController controller,
    Uri document,
    Map<String, dynamic> data,
  ) async {
    final mailbox = data['mailboxId'];
    final message = data['messageId'];
    final attachment = data['attachmentId'];
    final name = data['name'];
    if (_downloading ||
        mailbox is! String ||
        !_id.hasMatch(mailbox) ||
        message is! String ||
        !_id.hasMatch(message) ||
        attachment is! String ||
        (attachment != 'original' && !_id.hasMatch(attachment)) ||
        name is! String ||
        name.isEmpty) {
      return;
    }
    _downloading = true;
    try {
      final session = await _freshSession();
      if (session == null || controller != _controller) return;
      final url = document.resolve(
        '/mail-api/files/$mailbox/$message/$attachment',
      );
      final request = http.Request('GET', url)
        ..followRedirects = false
        ..headers['authorization'] = 'Bearer ${session.accessToken}';
      final response = await _http
          .send(request)
          .timeout(const Duration(seconds: 20));
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.stream.timeout(
        const Duration(seconds: 20),
      )) {
        if (response.statusCode != 200 ||
            bytes.length + chunk.length > _maxDownloadBytes) {
          throw StateError('Unable to download attachment');
        }
        bytes.add(chunk);
      }
      if (response.statusCode != 200) {
        throw StateError('Unable to download attachment');
      }
      if (!_sameSession || controller != _controller) return;
      final filename = name
          .replaceAll(RegExp(r'[^\p{L}\p{M}\p{N} ._()\-]', unicode: true), '_')
          .trim();
      await FilePicker.saveFile(
        fileName: filename.isEmpty || filename == '.' || filename == '..'
            ? attachment
            : filename,
        bytes: bytes.takeBytes(),
      );
    } catch (_) {
      if (_sameSession && controller == _controller && mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(widget.copy['downloadFailed']!)));
      }
    } finally {
      _downloading = false;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _retryTimer?.cancel();
    unawaited(_login.cancel());
    _http.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MobileWebmailScaffold(
    showBackButton: _controller == null || !_documentResponded,
    goBackInWebview: widget.platform == 'android' && _controller != null
        ? _goBackInWebview
        : null,
    body: switch (_controller) {
      final controller? => WebViewWidget(
        key: ObjectKey(controller),
        controller: controller,
      ),
      _ when _failed => Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(widget.copy['unavailable']!, textAlign: TextAlign.center),
            if (_sameSession)
              TextButton(onPressed: _open, child: Text(CommonStrings.retry)),
          ],
        ),
      ),
      _ => const Center(child: CircularProgressIndicator()),
    },
  );
}

class MobileWebmailScaffold extends StatefulWidget {
  const MobileWebmailScaffold({
    required this.body,
    required this.showBackButton,
    this.goBackInWebview,
    super.key,
  });

  final Widget body;
  final bool showBackButton;
  final Future<bool> Function()? goBackInWebview;

  @override
  State<MobileWebmailScaffold> createState() => _MobileWebmailScaffoldState();
}

class _MobileWebmailScaffoldState extends State<MobileWebmailScaffold> {
  bool _handlingBack = false;

  Future<void> _handleBack() async {
    final goBack = widget.goBackInWebview;
    if (_handlingBack || goBack == null) return;
    _handlingBack = true;
    try {
      if (await goBack().timeout(
        const Duration(seconds: 2),
        onTimeout: () => false,
      )) {
        return;
      }
      if (mounted && widget.goBackInWebview == goBack) {
        _leaveMail();
      }
    } finally {
      _handlingBack = false;
    }
  }

  void _leaveMail() {
    if (ModalRoute.of(context)?.isCurrent == true) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) => PopScope<void>(
    canPop: widget.goBackInWebview == null,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) unawaited(_handleBack());
    },
    child: AnnotatedRegion<SystemUiOverlayStyle>(
      value: ThemeConfig.systemUiOverlayStyle(),
      child: Scaffold(
        // Android edge-to-edge and iOS show the surface behind their bars.
        backgroundColor: ThemeConfig.appBarColor(),
        body: SafeArea(
          child: Stack(
            fit: StackFit.expand,
            children: [
              ColoredBox(
                color: Theme.of(context).scaffoldBackgroundColor,
                child: widget.body,
              ),
              if (widget.showBackButton)
                PositionedDirectional(
                  top: 8,
                  start: 8,
                  child: BackButton(
                    style: IconButton.styleFrom(
                      backgroundColor: ThemeConfig.appBarColor(),
                      foregroundColor: ThemeConfig.textColorForBackground(
                        ThemeConfig.appBarColor(),
                      ),
                    ),
                    onPressed: _leaveMail,
                  ),
                ),
            ],
          ),
        ),
      ),
    ),
  );
}
