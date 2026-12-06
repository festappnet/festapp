import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:auto_route/auto_route.dart';
import 'package:fstapp/components/users/user_strings.dart';
import 'package:fstapp/router_service.dart';
import 'package:fstapp/data_services/auth_service.dart';
import 'package:fstapp/services/toast_helper.dart';
import 'package:fstapp/styles/styles_config.dart';
import 'package:fstapp/theme_config.dart';
import 'package:fstapp/widgets/buttons_helper.dart';
import 'package:fstapp/widgets/internal_form_fields.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

@RoutePage()
class ForgotPasswordPage extends StatefulWidget {
  static const ROUTE = "forgotPassword";

  const ForgotPasswordPage({super.key});

  @override
  _ForgotPasswordPageState createState() => _ForgotPasswordPageState();
}

class _ForgotPasswordPageState extends State<ForgotPasswordPage> {
  final _formKey = GlobalKey<FormState>();
  final _emailController = TextEditingController();
  bool _isSending = false;
  bool _requestAccepted = false;
  @override
  void dispose() {
    _emailController.dispose();
    super.dispose();
  }

  Future<void> _requestReset() async {
    if (_isSending || !_formKey.currentState!.validate()) return;
    TextInput.finishAutofillContext();
    setState(() {
      _isSending = true;
      _requestAccepted = false;
    });
    try {
      await AuthService.resetPasswordForEmail(_emailController.text.trim());
      if (mounted) setState(() => _requestAccepted = true);
    } catch (_) {
      if (mounted) {
        await ToastHelper.Show(
          context,
          CommonStrings.unexpectedError,
          severity: ToastSeverity.NotOk,
        );
      }
    } finally {
      if (mounted) setState(() => _isSending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(UserStrings.forgotPassword),
        leading: BackButton(
          onPressed: () => RouterService.goBackOrInitial(context),
        ),
      ),
      body: Align(
        alignment: Alignment.center,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: StylesConfig.appMaxWidth),
          child: SingleChildScrollView(
            child: Form(
              key: _formKey,
              child: AutofillGroup(
                child: Column(
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.fromLTRB(15, 0, 15, 16),
                      child: Text(
                        UserStrings.existingAccountRecoveryHelp,
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 15),
                      child: InternalFormFields.email(
                        _emailController,
                        enabled: !_isSending,
                        onChanged: (_) {
                          if (_requestAccepted) {
                            setState(() => _requestAccepted = false);
                          }
                        },
                      ),
                    ),
                    if (_requestAccepted)
                      Padding(
                        padding: const EdgeInsets.all(16),
                        child: Semantics(
                          liveRegion: true,
                          child: Text(UserStrings.passwordResetRequestAccepted),
                        ),
                      ),
                    const SizedBox(height: 16),
                    ButtonsHelper.bigButton(
                      context: context,
                      onPressed: _isSending ? null : _requestReset,
                      label: UserStrings.sendResetEmail,
                      color: ThemeConfig.seed1,
                      textColor: Colors.white,
                      isEnabled: !_isSending,
                      height: 50.0,
                      width: 380.0,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
