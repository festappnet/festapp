import 'package:easy_localization/easy_localization.dart';

String organizerSenderText(String key, {List<String>? args}) =>
    'OrganizerEmailSender.$key'.tr(args: args);
