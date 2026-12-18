import 'cz_banks.dart';
import 'bank_sync_warning.dart';

class BankAccountModel {
  final int id;
  // force cache invalidation
  final String? accountNumber;
  final String? title;
  final String? creditorName;
  final String type;
  final bool isAdmin;
  final bool resalePayoutsAvailable;
  final int priority;

  final String? tokenMasked;
  final DateTime? tokenExpiryDate;
  final List<String> supportedCurrencies;
  final List<String> linkedUnits;
  final String? pairingCode;
  final BankSyncConnection? bankSync;
  final BankSyncWarning? bankSyncWarning;
  final String? accountNumberHumanReadable;
  final DateTime? lastFetchTime;
  final DateTime? lastFioFetchTime;

  BankAccountModel({
    required this.id,
    this.accountNumber,
    this.title,
    this.creditorName,
    this.priority = 0,
    this.type = 'FIO',
    this.isAdmin = false,
    this.resalePayoutsAvailable = false,
    this.tokenMasked,
    this.tokenExpiryDate,
    List<String> supportedCurrencies = const [],
    List<String> linkedUnits = const [],
    this.accountNumberHumanReadable,
    this.lastFetchTime,
    this.lastFioFetchTime,
    this.pairingCode,
    this.bankSync,
    this.bankSyncWarning,
  }) : supportedCurrencies = List.unmodifiable(supportedCurrencies),
       linkedUnits = List.unmodifiable(linkedUnits);

  /// Matches the providers supported by the BankSync email parsers.
  bool get supportsEmailConnection =>
      bankSyncProviderForAccount(accountNumber) != null;

  factory BankAccountModel.fromJson(Map<String, dynamic> json) {
    return BankAccountModel(
      id: json['id'],
      bankSyncWarning: json['bank_sync_warning'] is Map<String, dynamic>
          ? BankSyncWarning.fromJson(json['bank_sync_warning'])
          : null,
      bankSync: json['bank_sync'] is Map
          ? BankSyncConnection.fromJson(
              Map<String, dynamic>.from(json['bank_sync']),
            )
          : null,
      accountNumber: json['account_number'],
      title: json['title'],
      creditorName: json['creditor_name'],
      priority: json['priority'] ?? 0,
      type: json['type'] ?? 'FIO',
      isAdmin: json['is_admin'] ?? false,
      resalePayoutsAvailable: json['resale_payouts_available'] == true,
      tokenMasked: json['token_masked'],
      tokenExpiryDate: json['token_expiry_date'] != null
          ? DateTime.parse(json['token_expiry_date'])
          : null,
      supportedCurrencies:
          (json['supported_currencies'] as List<dynamic>?)
              ?.map((e) => e.toString())
              .toList() ??
          [],
      linkedUnits:
          (json['linked_units'] as List<dynamic>?)
              ?.map((e) => e.toString())
              .toList() ??
          [],
      accountNumberHumanReadable: json['account_number_human_readable'],
      lastFioFetchTime: json['last_fio_fetch_time'] != null
          ? DateTime.parse(json['last_fio_fetch_time'])
          : null,
      lastFetchTime: json['last_fetch_time'] != null
          ? DateTime.parse(json['last_fetch_time'])
          : null,
      pairingCode: json['pairing_code'] == '************'
          ? null
          : json['pairing_code'],
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'account_number': accountNumber,
      'title': title,
      'creditor_name': creditorName,
      'priority': priority,
      'type': type,
      'is_admin': isAdmin,
      'resale_payouts_available': resalePayoutsAvailable,
      'token_masked': tokenMasked,
      'token_expiry_date': tokenExpiryDate?.toIso8601String(),
      'supported_currencies': supportedCurrencies,
      'account_number_human_readable': accountNumberHumanReadable,
      'last_fio_fetch_time': lastFioFetchTime?.toIso8601String(),
      'last_fetch_time': lastFetchTime?.toIso8601String(),
      'pairing_code': pairingCode,
      'bank_sync': bankSync?.toJson(),
      'bank_sync_warning': bankSyncWarning?.toJson(),
    };
  }

  BankAccountModel copyWith({
    int? id,
    String? accountNumber,
    String? title,
    String? creditorName,
    String? type,
    bool? isAdmin,
    int? priority,
    String? tokenMasked,
    DateTime? tokenExpiryDate,
    List<String>? supportedCurrencies,
    List<String>? linkedUnits,
    String? accountNumberHumanReadable,
    DateTime? lastFetchTime,
    DateTime? lastFioFetchTime,
    String? pairingCode,
    BankSyncConnection? bankSync,
  }) {
    return BankAccountModel(
      id: id ?? this.id,
      accountNumber: accountNumber ?? this.accountNumber,
      title: title ?? this.title,
      creditorName: creditorName ?? this.creditorName,
      type: type ?? this.type,
      isAdmin: isAdmin ?? this.isAdmin,
      resalePayoutsAvailable: resalePayoutsAvailable,
      priority: priority ?? this.priority,
      tokenMasked: tokenMasked ?? this.tokenMasked,
      tokenExpiryDate: tokenExpiryDate ?? this.tokenExpiryDate,
      supportedCurrencies: supportedCurrencies ?? this.supportedCurrencies,
      linkedUnits: linkedUnits ?? this.linkedUnits,
      accountNumberHumanReadable:
          accountNumberHumanReadable ?? this.accountNumberHumanReadable,
      lastFetchTime: lastFetchTime ?? this.lastFetchTime,
      lastFioFetchTime: lastFioFetchTime ?? this.lastFioFetchTime,
      pairingCode: pairingCode ?? this.pairingCode,
      bankSync: bankSync ?? this.bankSync,
      bankSyncWarning: bankSync == null ? bankSyncWarning : null,
    );
  }
}

class BankAccountUser {
  final String userId;
  final String? email;
  final String? name;
  final String? surname;
  final bool isAdmin;
  final bool isSupport;

  BankAccountUser({
    required this.userId,
    this.email,
    this.name,
    this.surname,
    this.isAdmin = false,
    this.isSupport = false,
  });

  factory BankAccountUser.fromJson(Map<String, dynamic> json) {
    return BankAccountUser(
      userId: json['user_id'],
      email: json['email'],
      name: json['name'],
      surname: json['surname'],
      isAdmin: json['is_admin'] ?? false,
      isSupport: json['is_support'] ?? false,
    );
  }
}

class BankSyncConnection {
  final String state;
  final String mode;
  final String? receivingAddress;
  final DateTime? bankPullAt;
  final DateTime? receiverCommitAt;
  final String? lastError;
  final BankSyncFailure? lastFailure;
  final bool warningPending;
  final String? tokenMasked;
  BankSyncConnection.fromJson(Map<String, dynamic> json)
    : state = json['state'] as String,
      mode = json['mode'] as String,
      receivingAddress = json['receiving_address'] as String?,
      bankPullAt = DateTime.tryParse(json['bank_pull_at']?.toString() ?? ''),
      receiverCommitAt = DateTime.tryParse(
        json['receiver_commit_at']?.toString() ?? '',
      ),
      lastError = json['last_error'] as String?,
      warningPending = json['warning_pending'] == true,
      lastFailure = json['last_failure'] is Map<String, dynamic>
          ? BankSyncFailure.fromJson(
              json['last_failure'] as Map<String, dynamic>,
            )
          : null,
      tokenMasked = json['token_masked'] as String?;
  Map<String, dynamic> toJson() => {
    'state': state,
    'mode': mode,
    'receiving_address': receivingAddress,
    'bank_pull_at': bankPullAt?.toIso8601String(),
    'receiver_commit_at': receiverCommitAt?.toIso8601String(),
    'last_error': lastError,
    'warning_pending': warningPending,
    'last_failure': lastFailure?.toJson(),
    'token_masked': tokenMasked,
  };
}

/// Admin-only safe diagnostic projection supplied by bank-sync-manage.
class BankSyncFailure {
  final Map<String, dynamic> _data;
  BankSyncFailure.fromJson(Map<String, dynamic> json)
    : _data = Map.unmodifiable(json);
  String get code => _data['code'] as String;
  String get stage => _data['stage'] as String;
  String? get id => _data['id'] as String?;
  DateTime? get occurredAt =>
      DateTime.tryParse(_data['occurred_at']?.toString() ?? '');
  String? get operation => _data['operation'] as String?;
  String? get transport => _data['transport'] as String?;
  int? get httpStatus => _data['http_status'] as int?;
  String? get documentShape => _data['document_shape'] as String?;
  String? get statementShape => _data['statement_shape'] as String?;
  String? get infoShape => _data['info_shape'] as String?;
  Map<String, dynamic> toJson() => Map.of(_data);
}
