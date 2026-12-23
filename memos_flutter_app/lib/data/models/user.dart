class User {
  const User({
    required this.name,
    required this.username,
    required this.displayName,
    required this.avatarUrl,
    required this.description,
  });

  final String name;
  final String username;
  final String displayName;
  final String avatarUrl;
  final String description;

  const User.empty()
      : name = '',
        username = '',
        displayName = '',
        avatarUrl = '',
        description = '';

  // The calendar API names users by username, not numeric database ID.
  static final usernameResource = RegExp(r'^users/[A-Za-z0-9_-]+$');

  static bool hasCanonicalResourceName(Map<String, dynamic> json) {
    final name = json['name'];
    final username = json['username'];
    return name is String &&
        username is String &&
        usernameResource.hasMatch(name) &&
        name == 'users/$username';
  }

  factory User.fromJson(Map<String, dynamic> json) {
    final username = (json['username'] as String?) ?? (json['email'] as String?) ?? '';
    final avatarUrl = (json['avatarUrl'] as String?) ?? (json['avatar_url'] as String?) ?? (json['avatarURL'] as String?) ?? '';
    final description = (json['description'] as String?) ?? '';
    final rawName = (json['name'] as String?) ?? '';
    final idRaw = json['id'] ?? json['userId'] ?? json['user_id'];
    final id = idRaw?.toString() ?? '';
    final rawNameTrimmed = rawName.trim();
    final idTrimmed = id.trim();
    final name = rawNameTrimmed.startsWith('users/')
        ? rawNameTrimmed
        : (rawNameTrimmed.contains('/') && rawNameTrimmed.split('/').last.isNotEmpty)
            ? rawNameTrimmed
            : idTrimmed.isNotEmpty
                ? 'users/$idTrimmed'
                : (int.tryParse(rawNameTrimmed) != null ? 'users/$rawNameTrimmed' : rawNameTrimmed);
    final displayNameCandidate = (json['displayName'] as String?) ??
        (json['display_name'] as String?) ??
        (json['nickname'] as String?) ??
        (rawName.trim().startsWith('users/') ? null : rawName.trim());
    final displayName = (displayNameCandidate != null && displayNameCandidate.trim().isNotEmpty)
        ? displayNameCandidate.trim()
        : username;

    return User(
      name: name,
      username: username,
      displayName: displayName,
      avatarUrl: avatarUrl,
      description: description,
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'username': username,
        'displayName': displayName,
        'avatarUrl': avatarUrl,
        'description': description,
      };
}
