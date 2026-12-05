/// Saved Parable hosts: configs in SharedPreferences, tokens in the
/// [SecretStore].
///
/// The token is the only secret. Parable prints it (and a QR code carrying
/// it) at startup; the phone needs it to authenticate every request.
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../remote/parable/parable_host_config.dart';
import '../remote/secret_store.dart';
import 'hosts_state.dart' show secretStoreProvider;

/// The saved Parable hosts.
class ParableHostsState {
  const ParableHostsState({this.hosts = const [], this.loaded = false, this.readError});

  final List<ParableHostConfig> hosts;
  final bool loaded;
  final AsyncError<Never>? readError;

  ParableHostConfig? byId(String id) {
    for (final host in hosts) {
      if (host.id == id) return host;
    }
    return null;
  }
}

/// Where the Parable tokens live in the secret store.
class ParableSecrets {
  const ParableSecrets({this.token});

  /// The server's access token.
  final String? token;

  static String tokenKey(String hostId) => 'parable.$hostId.token';
}

/// Reads and writes the saved Parable hosts.
class ParableHostsController extends Notifier<ParableHostsState> {
  static const prefsKey = 'parable_hosts';

  SecretStore get _secrets => ref.read(secretStoreProvider);
  Future<void>? _loadAttempt;

  @override
  ParableHostsState build() {
    _loadAttempt = _load();
    return const ParableHostsState();
  }

  /// Shares the current read. A failed read is retried on the next request.
  Future<void> get ready => _loadAttempt ??= _load();

  Future<void> _load() async {
    final owner = ref;
    final String? raw;
    try {
      raw = (await SharedPreferences.getInstance()).getString(prefsKey);
    } catch (error, stack) {
      if (owner.mounted) {
        _loadAttempt = null;
        state = ParableHostsState(readError: AsyncError(error, stack));
      }
      return;
    }
    var hosts = const <ParableHostConfig>[];
    try {
      if (raw != null) {
        final list = jsonDecode(raw);
        if (list is List) {
          hosts = list.map(ParableHostConfig.fromJson).whereType<ParableHostConfig>().toList();
        }
      }
    } catch (_) {
      // Corrupt JSON in a readable store: start empty rather than fail.
    }
    if (owner.mounted) state = ParableHostsState(hosts: hosts, loaded: true);
  }

  Future<bool> _waitForSnapshot() async {
    final owner = ref;
    await ready;
    return owner.mounted && state.loaded;
  }

  Future<bool> _persist(List<ParableHostConfig> hosts) async {
    state = ParableHostsState(hosts: List.unmodifiable(hosts), loaded: true);
    try {
      final prefs = await SharedPreferences.getInstance();
      return await prefs.setString(prefsKey, jsonEncode([for (final h in hosts) h.toJson()]));
    } catch (_) {
      return false;
    }
  }

  /// Saves (or replaces) a host, and stores its token when one is given.
  Future<bool> save(ParableHostConfig config, {String? token}) async {
    if (!await _waitForSnapshot()) return false;
    if (token != null) {
      final key = ParableSecrets.tokenKey(config.id);
      if (token.isEmpty) {
        await _secrets.delete(key);
      } else {
        await _secrets.write(key, token);
      }
    }
    final hosts = [...state.hosts];
    final index = hosts.indexWhere((h) => h.id == config.id);
    if (index >= 0) {
      hosts[index] = config;
    } else {
      hosts.add(config);
    }
    return _persist(hosts);
  }

  /// The token of a host, or null when it was never saved.
  Future<String?> loadToken(String hostId) async {
    try {
      return await _secrets.read(ParableSecrets.tokenKey(hostId));
    } catch (_) {
      return null;
    }
  }

  /// Forgets a host and its token.
  Future<bool> remove(String hostId) async {
    if (!await _waitForSnapshot()) return false;
    try {
      await _secrets.delete(ParableSecrets.tokenKey(hostId));
    } catch (_) {
      // The config is still forgotten; a leftover secret is harmless.
    }
    final hosts = state.hosts.where((h) => h.id != hostId).toList();
    return _persist(hosts);
  }

  /// A fresh host id.
  String newId() => ParableHostConfig.newId(math.Random());
}

final parableHostsProvider =
    NotifierProvider<ParableHostsController, ParableHostsState>(ParableHostsController.new);

/// The hosts the person can pick from, in the order they were added.
final parableHostListProvider = Provider<List<ParableHostConfig>>(
  (ref) => ref.watch(parableHostsProvider.select((s) => s.hosts)),
);

/// A host's token, loaded from the secret store.
///
/// The token lives in the keystore, so it is read asynchronously; this
/// provider starts empty and refreshes once the read lands.
final parableHostTokenProvider = FutureProvider.family<String?, String>((ref, hostId) async {
  // Re-read when the host list changes (a new token was saved).
  ref.watch(parableHostsProvider.select((s) => s.byId(hostId)));
  return ref.read(parableHostsProvider.notifier).loadToken(hostId);
});
