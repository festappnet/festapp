class OrganizationAdministrator {
  final String id;
  final String? name;
  final String? email;
  final bool isHidden;

  OrganizationAdministrator.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      name = json['name'] as String?,
      email = json['email'] as String?,
      isHidden = json['is_hidden'] as bool;
}
