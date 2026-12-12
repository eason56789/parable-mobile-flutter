/// One saved Parable host: a computer running `parable --bind … --qr`.
///
/// The config holds no secrets: the token lives in the [SecretStore] under
/// the host's id, like the SSH hosts' passwords.
library;

import 'dart:math' as math;

/// One saved Parable server.
class ParableHostConfig {
  const ParableHostConfig({
    required this.id,
    required this.name,
    required this.host,
    required this.port,
    this.workspace,
    this.baseUrlOverride,
  });

  /// Stable id (`parable-<hex>`); also the secret-store namespace.
  final String id;

  /// What the person calls it ("我的电脑", "公司那台").
  final String name;

  /// Host name or address ("100.64.1.2", "my-pc.local").
  final String host;

  /// The port Parable listens on.
  final int port;

  /// Default working directory for new conversations (null: the server's own).
  final String? workspace;

  /// 完整连接地址（OpenTunnel 的 https://…）。有它时优先于 host/port：
  /// 隧道地址带 https 与域名，塞不进 host 字段。
  final String? baseUrlOverride;

  /// The base URL the client talks to.
  String get baseUrl => baseUrlOverride ?? 'http://$host:$port';

  /// Fields that require a new connection when they change.
  String get connectionKey => baseUrlOverride ?? '$host\u0000$port';

  ParableHostConfig copyWith({
    String? name,
    String? host,
    int? port,
    String? workspace,
    bool clearWorkspace = false,
    String? baseUrlOverride,
  }) {
    return ParableHostConfig(
      id: id,
      name: name ?? this.name,
      host: host ?? this.host,
      port: port ?? this.port,
      workspace: clearWorkspace ? null : (workspace ?? this.workspace),
      baseUrlOverride: baseUrlOverride ?? this.baseUrlOverride,
    );
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'host': host,
    'port': port,
    if (workspace != null) 'workspace': workspace,
    if (baseUrlOverride != null) 'baseUrlOverride': baseUrlOverride,
  };

  static ParableHostConfig? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    final host = json['host'];
    if (id is! String || host is! String) return null;
    final port = json['port'];
    return ParableHostConfig(
      id: id,
      name: json['name'] is String ? json['name'] as String : host,
      host: host,
      port: port is num ? port.toInt() : 7788,
      workspace: json['workspace'] is String ? json['workspace'] as String : null,
      baseUrlOverride: json['baseUrlOverride'] is String ? json['baseUrlOverride'] as String : null,
    );
  }

  /// A fresh id for a new host.
  static String newId(math.Random random) {
    final suffix = List.generate(6, (_) => random.nextInt(16).toRadixString(16)).join();
    return 'parable-$suffix';
  }
}
