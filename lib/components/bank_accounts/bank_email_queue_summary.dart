/// The accounts in each entry share one verified bank connection.
class BankEmailQueueSummary {
  const BankEmailQueueSummary({
    required this.connectionId,
    required this.accounts,
    required this.pendingCount,
  });

  final int connectionId;
  final List<BankEmailQueueAccount> accounts;
  final int pendingCount;

  factory BankEmailQueueSummary.fromJson(Map<String, dynamic> json) =>
      BankEmailQueueSummary(
        connectionId: json['connection_id'] as int,
        accounts: (json['accounts'] as List)
            .cast<Map<String, dynamic>>()
            .map(BankEmailQueueAccount.fromJson)
            .toList(growable: false),
        pendingCount: json['pending_count'] as int,
      );
}

class BankEmailQueueAccount {
  const BankEmailQueueAccount(this.id, this.title, this.number);
  final int id;
  final String? title;
  final String? number;

  factory BankEmailQueueAccount.fromJson(Map<String, dynamic> json) =>
      BankEmailQueueAccount(
        json['id'] as int,
        json['title'] as String?,
        json['account_number'] as String?,
      );

  String get label {
    final parts = [
      title?.trim(),
      number?.trim(),
    ].whereType<String>().where((part) => part.isNotEmpty).toSet();
    return parts.isEmpty ? '#$id' : parts.join(' · ');
  }
}
