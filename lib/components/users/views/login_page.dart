import 'dart:async';

import 'package:fstapp/services/help_destination.dart';
import 'package:fstapp/services/organizer_destination.dart';
import 'package:fstapp/services/launch_url_service.dart';
import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show AuthException, Supabase;
import 'package:fstapp/components/users/widgets/google_login_panel.dart';
import 'package:fstapp/components/users/widgets/passkey_login_actions.dart';
import 'package:fstapp/components/users/widgets/account_verification_dialog.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/services/app_logger.dart';
import 'package:fstapp/services/google_auth_service.dart';
import 'package:auto_route/auto_route.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/components/users/user_strings.dart';
import 'package:fstapp/components/users/login_feedback.dart';
import 'package:fstapp/router_service.dart';
import 'package:fstapp/data_services/auth_service.dart';
import 'package:fstapp/components/users/views/forgot_password_page.dart';
import 'package:fstapp/components/app_management/settings_page.dart';
import 'package:fstapp/components/users/views/signup_page.dart';
import 'package:fstapp/components/users/widgets/profile_legal_link.dart';
import 'package:fstapp/services/toast_helper.dart';
import 'package:fstapp/styles/styles_config.dart';
import 'package:fstapp/theme_config.dart';
import 'package:fstapp/widgets/buttons_helper.dart';
import 'package:fstapp/widgets/internal_form_fields.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/widgets/password_field.dart';
import 'package:fstapp/components/features/feature_constants.dart';
import 'package:fstapp/components/features/feature_service.dart';
import 'package:fstapp/components/reception/reception_strings.dart';
import 'package:fstapp/components/reception/login_qr_transition.dart';
import 'package:fstapp/components/reception/login_qr_scanner_page.dart';
import 'package:fstapp/services/account_mfa_settings_service.dart';
import 'package:fstapp/app_router.gr.dart';

@RoutePage()
class LoginPage extends StatefulWidget {
  static const ROUTE = "login";
  final String? redirect;
  const LoginPage({super.key, @QueryParam('redirect') this.redirect});

  @override
  _LoginPageState createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  bool _isLoading = false;
  bool _resolvingInitialSession = false;
  bool _initialNavigationFailed = false;
  bool _passkeyAvailable = false;
  String? _recoveryOrigin;
  String? _passkeyError;
  LoginQrTransitionState? _qrTransition;

  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();
  final _formKey = GlobalKey<FormState>();

  @override
  void initState() {
    super.initState();
    GoogleAuthService.state.addListener(_googleStateChanged);
    _loadPasskeyAvailability();
    _loadRecovery();
    _resolvingInitialSession =
        (AppConfig.isWebclientSupported || !AppConfig.isAppSupported) &&
            !GoogleAuthService.hasCallback &&
            !GoogleAuthService.isContinuation;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_resolvingInitialSession) _checkAutoRedirect();
    });
  }

  void _googleStateChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _loadRecovery() async {
    final organization = AppConfig.organization;
    try {
      final origin = await Supabase.instance.client.rpc('passkey_recovery_origin_v1',
          params: {'p_organization': organization});
      if (mounted && organization == AppConfig.organization &&
          origin is String && origin == Uri.parse(AppConfig.webLink).origin) {
        setState(() => _recoveryOrigin = origin);
      }
    } catch (_) {
      // A missing or unavailable policy leaves the entry hidden.
    }
  }

  Future<void> _loadPasskeyAvailability() async {
    final available = await AccountMfaSettingsService.passkeySignInAvailable();
    if (!mounted || !available) return;
    setState(() => _passkeyAvailable = true);
  }

  Future<void> _signInWithPasskey() => _signIn(
    () => AuthService.loginWithPasskey(
      isActive: () => mounted && !GoogleAuthService.isContinuation,
    ),
    reportError: (error) {
      final code = error is AuthException ? error.message
          : error is TimeoutException ? 'passkey_timed_out' : null;
      setState(() => _passkeyError = UserStrings.passkeySignInError(code));
    },
  );

  Future<void> _signIn(
    Future<void> Function() authenticate, {
    void Function(Object)? reportError,
  }) async {
    if (_isLoading) return;
    setState(() {
      _isLoading = true;
      _passkeyError = null;
    });
    try {
      if (!await signInWithAccountVerification(context, authenticate)) return;
      await finishSuccessfulSignIn(
        navigate: () => _refreshSignedInStatus(null),
        recoverNavigation: _recoverAuthenticatedNavigation,
        showFeedback: _showSignInSuccess,
      );
    } catch (error) {
      if (mounted) (reportError ?? _onError)(error);
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _checkAutoRedirect() async {
    try {
      if (GoogleAuthService.hasCallback || GoogleAuthService.isContinuation) {
        return;
      }
      final loggedIn = await ensureAuthenticatedSession(
        isLoggedIn: AuthService.isLoggedIn,
        restoreSession: AuthService.tryAuthUser,
      ).timeout(const Duration(seconds: 10));
      if (mounted && !loggedIn && kIsWeb &&
          OrganizerDestination.isCreate(widget.redirect)) {
        await LaunchUrlService.openExternalUrl('/login?create=1',
            inCurrentWindow: true);
        return;
      }
      if (!mounted ||
          !loggedIn ||
          GoogleAuthService.hasCallback ||
          GoogleAuthService.isContinuation) {
        return;
      }
      final verification = await AuthService.pendingAccountVerification()
          .timeout(const Duration(seconds: 10));
      if (!mounted) return;
      if (verification != null &&
          !await showAccountVerification(context, verification)) {
        return;
      }
      if (!mounted) return;
      // Help onboarding includes human-paced event selection and setup. A
      // navigation timeout would mark that still-running wizard as failed.
      if (HelpDestination.parse(widget.redirect) != null ||
        OrganizerDestination.isCreate(widget.redirect)) {
        await _refreshSignedInStatus(null);
      } else {
        await _refreshSignedInStatus(null).timeout(const Duration(seconds: 15));
      }
    } catch (error) {
      AppLogger.error('Initial signed-in navigation failed: $error');
      _initialNavigationFailed = true;
    } finally {
      if (mounted) setState(() => _resolvingInitialSession = false);
    }
  }

  Future<void> _recoverAuthenticatedNavigation() async {
    if (!mounted) return;
    if (HelpDestination.parse(widget.redirect) != null ||
        OrganizerDestination.isCreate(widget.redirect)) {
      setState(() => _initialNavigationFailed = true);
      return;
    }
    RouterService.popOrHome(context);
  }

  @override
  void dispose() {
    GoogleAuthService.state.removeListener(_googleStateChanged);
    _emailController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Session restoration and administration routing own the initial surface.
    // Do not render signed-out controls for an already authenticated account.
    if (_resolvingInitialSession) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (_initialNavigationFailed) {
      return Scaffold(
          body: Center(
              child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(CommonStrings.unexpectedError),
          const SizedBox(height: 16),
          FilledButton(
              onPressed: () {
                setState(() {
                  _initialNavigationFailed = false;
                  _resolvingInitialSession = true;
                });
                _checkAutoRedirect();
              },
              child: Text(CommonStrings.retry)),
        ],
      )));
    }
    List<Widget> actions = [
      if (FeatureService.isFeatureEnabled(FeatureConstants.reception))
        IconButton(
          tooltip: ReceptionStrings.scan,
          icon: const Icon(Icons.qr_code_scanner),
          onPressed: _isLoading ? null : _loginWithQr,
        ),
      IconButton(
        icon: Icon(Icons.settings),
        onPressed: () => RouterService.navigate(context, SettingsPage.ROUTE),
      ),
    ];

    return Scaffold(
      appBar: AppBar(
        centerTitle: true,
        title: Text(UserStrings.signIn),
        leading: BackButton(
          onPressed: () => RouterService.popOrHome(context),
        ),
        actions: actions,
      ),
      bottomNavigationBar: const SafeArea(
        top: false,
        child: Padding(
          padding: EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: AppLegalLinks(),
        ),
      ),
      body: Stack(children: [
        Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: StylesConfig.formMaxWidthMid),
            child: SingleChildScrollView(
              child: Form(
                key: _formKey,
                child: AutofillGroup(
                  child: Column(
                    children: <Widget>[
                      const SizedBox(
                        height: 24,
                      ),
                      GoogleLoginPanel(
                          passkeyActions: _passkeyAvailable && !AuthService.isLoggedIn()
                              ? PasskeyLoginActions(
                                  onSignIn: _isLoading ? null : _signInWithPasskey,
                                  feedback: _passkeyError,
                                )
                              : null,
                          returnPath: widget.redirect,
                          onAuthenticated: () =>
                              RouterService.handlePostLoginNavigation(context,
                                  fallbackPath: widget.redirect ??
                                      GoogleAuthService.state.value
                                          .result['returnPath'] as String?,
                                  useReplacement: true)),
                      if (!GoogleAuthService.isContinuation) ...[
                        if (_recoveryOrigin != null)
                          TextButton(
                            onPressed: _isLoading ? null : () => LaunchUrlService.openExternalUrl(
                              '$_recoveryOrigin/login#recover-key', inCurrentWindow: kIsWeb),
                            child: Text(UserStrings.accountSecurity('recoverKey')),
                          ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: InternalFormFields.email(_emailController),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(
                              left: 16, right: 16, top: 16),
                          child: PasswordField(
                              label: UserStrings.passwordOrCode,
                              controller: _passwordController,
                              passwordType: AutofillHints.password),
                        ),
                        const SizedBox(
                          height: 16,
                        ),
                        ButtonsHelper.bigButton(
                          context: context,
                          label: UserStrings.signIn,
                          onPressed: () async {
                            if (_formKey.currentState!.validate()) {
                              TextInput.finishAutofillContext();
                              await _signIn(() => AuthService.login(
                                AppConfig.getUserPrefix(_emailController.text),
                                _passwordController.text,
                              ));
                            }
                          },
                          color: ThemeConfig.seed1,
                          textColor: Colors.white,
                          isEnabled: !_isLoading,
                        ),
                        const SizedBox(
                          height: 8,
                        ),
                        Container(
                            padding: const EdgeInsets.all(8.0),
                            alignment: Alignment.topRight,
                            child: TextButton(
                                onPressed: () => RouterService.navigate(
                                    context, ForgotPasswordPage.ROUTE),
                                child: Text(UserStrings.forgotPassword,
                                    style: StylesConfig.normalTextStyle))),
                        if (RightsService.occasionLinkModel?.organization
                                ?.isRegistrationEnabled ??
                            false)
                          Padding(
                            padding: const EdgeInsets.all(12),
                            child: Wrap(
                              alignment: WrapAlignment.center,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: 8,
                              children: [
                                Text(UserStrings.firstTime,
                                    style: StylesConfig.normalTextStyle),
                                TextButton(
                                  onPressed: () => RouterService.navigate(
                                      context,
                                      HelpDestination.authenticationPath(
                                          SignupPage.ROUTE, widget.redirect)),
                                  child: Text(UserStrings.signUp,
                                      style: StylesConfig.normalTextStyle),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        if (_qrTransition != null)
          Positioned.fill(
            child: LoginQrTransition(
              state: _qrTransition!,
              title: _qrTransition == LoginQrTransitionState.success
                  ? ReceptionStrings.signedIn
                  : ReceptionStrings.signingIn,
              subtitle: _qrTransition == LoginQrTransitionState.success
                  ? ReceptionStrings.openingApp
                  : ReceptionStrings.verifyingQr,
            ),
          ),
      ]),
    );
  }

  Future<void> _loginWithQr() async {
    final credential = await context.router
        .push<ReceptionLoginCredential>(const LoginQrScannerRoute());
    if (credential == null || !mounted) return;
    await _loginWithReceptionCredential(
      () => switch (credential.type) {
        ReceptionLoginCredentialType.qr =>
          AuthService.loginWithQr(credential.value),
        ReceptionLoginCredentialType.manualCode =>
          AuthService.loginWithManualCode(credential.value),
      },
    );
  }

  Future<void> _loginWithReceptionCredential(
      Future<void> Function() authenticate) async {
    setState(() {
      _isLoading = true;
      _qrTransition = LoginQrTransitionState.signingIn;
    });
    try {
      final signedIn = await signInWithAccountVerification(context, authenticate);
      if (!signedIn) return;
      if (!mounted) return;
      setState(() => _qrTransition = LoginQrTransitionState.success);
      await Future<void>.delayed(const Duration(milliseconds: 900));
      if (!mounted) return;
      await finishSuccessfulSignIn(
        navigate: () => _refreshSignedInStatus(null),
        recoverNavigation: _recoverAuthenticatedNavigation,
        showFeedback: _showSignInSuccess,
      );
    } catch (error) {
      if (mounted) setState(() => _qrTransition = null);
      _onError(error);
    } finally {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _qrTransition = null;
        });
      }
    }
  }

  Future<void> _refreshSignedInStatus(dynamic value) async {
    final loggedIn = await ensureAuthenticatedSession(
      isLoggedIn: AuthService.isLoggedIn,
      restoreSession: AuthService.tryAuthUser,
    );
    if (!mounted) return;
    if (loggedIn) {
      await RouterService.handlePostLoginNavigation(context,
          fallbackPath: widget.redirect ??
              GoogleAuthService.state.value.result['returnPath'] as String?);
    }
  }

  Future<void> _showSignInSuccess() async {
    final visibleContext = RouterService.router.navigatorKey.currentContext;
    if (visibleContext == null) return;
    await ToastHelper.Show(visibleContext, UserStrings.signInSuccess);
  }

  void _onError(Object error) {
    ToastHelper.Show(context, UserStrings.invalidCredentials,
        severity: ToastSeverity.NotOk);
  }
}
