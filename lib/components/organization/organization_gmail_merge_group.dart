class OrganizationGmailMergeGroup {
  const OrganizationGmailMergeGroup({
    required this.retainedUser,
    required this.retainedEmail,
    required this.retiredUsers,
    required this.retiredEmails,
    required this.canMerge,
  });

  factory OrganizationGmailMergeGroup.fromJson(Map<String, dynamic> json) =>
      OrganizationGmailMergeGroup(
        retainedUser: json['retained_user'] as String,
        retainedEmail: json['retained_email'] as String,
        retiredUsers: List<String>.from(json['retired_users'] as List),
        retiredEmails: List<String>.from(json['retired_emails'] as List),
        canMerge: json['can_merge'] as bool,
      );

  final String retainedUser;
  final String retainedEmail;
  final List<String> retiredUsers;
  final List<String> retiredEmails;
  final bool canMerge;
}
