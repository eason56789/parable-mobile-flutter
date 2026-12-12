// The Parable pairing deep link.
//
// Parable prints a QR code on the computer:
//
//     parable://connect?host=100.64.1.2&port=7788&token=…&name=my-pc
//
// The phone's camera app can open it (Android asks which app to use; this
// app declares the `parable` scheme), or the app's own scanner reads the
// same text. Either way the host and its token arrive here and the phone
// saves the host and connects to it.
//
// The token is the only secret and it goes straight to the keystore.

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/hosts_state.dart' show HostRef, activeHostProvider;
import '../../state/parable_hosts_state.dart';
import '../../remote/parable/parable_host_config.dart';
import 'app_links.dart';

/// The scheme of the Parable pairing link (`parable://connect`).
const parableLinkScheme = 'parable';

/// The host of the Parable pairing link (`parable://connect`).
const parableLinkHost = 'connect';

/// A parsed Parable pairing link.
class ParablePairingLink {
  const ParablePairingLink({
    required this.host,
    required this.port,
    required this.token,
    this.name,
    this.url,
  });

  final String host;
  final int port;
  final String token;
  final String? name;

  /// 可选的完整连接地址（如 OpenTunnel 的 https://xxx.opentunnel.xyz）。
  /// 有它时优先于 host/port —— 隧道地址带 https 和域名，塞不进 host。
  final String? url;

  /// Parses `parable://connect?host=…&port=…&token=…&name=…`.
  ///
  /// Returns null for anything that is not a Parable pairing link, or for one
  /// without a host or a token (both are required to connect).
  static ParablePairingLink? parse(Uri uri) {
    if (uri.scheme != 'parable' || uri.host != parableLinkHost) return null;
    final host = uri.queryParameters['host'];
    final token = uri.queryParameters['token'];
    if (host == null || host.isEmpty || token == null || token.isEmpty) return null;
    final port = int.tryParse(uri.queryParameters['port'] ?? '') ?? 7788;
    final name = uri.queryParameters['name'];
    final rawUrl = uri.queryParameters['url'];
    final url = rawUrl == null || rawUrl.isEmpty ? null : rawUrl;
    return ParablePairingLink(
      host: host,
      port: port,
      token: token,
      name: name == null || name.isEmpty ? null : name,
      url: url,
    );
  }
}

/// Registers the `parable://connect` handler.
///
/// The handler saves the host (with its token in the keystore), so the phone
/// is connected without another tap.
///
/// It reads through [container] rather than a widget's `Ref`: the handler
/// outlives the widget that registered it, and a link can arrive while the
/// app is cold-started.
VoidCallback registerParableLinks(LinkRouter router, ProviderContainer container) {
  return router.registerLinkHandler(parableLinkHost, (uri) async {
    final link = ParablePairingLink.parse(uri);
    if (link == null) return false;
    final hosts = container.read(parableHostsProvider.notifier);
    // One host per address: re-scanning the same code replaces its token
    // instead of piling up duplicates.
    final existing =
        container.read(parableHostsProvider).hosts.where((h) => h.host == link.host).firstOrNull;
    final config = ParableHostConfig(
      id: existing?.id ?? hosts.newId(),
      name: link.name ?? existing?.name ?? link.host,
      host: link.host,
      port: link.port,
      workspace: existing?.workspace,
      baseUrlOverride: link.url ?? existing?.baseUrlOverride,
    );
    await hosts.save(config, token: link.token);
    // Connect to it right away: the person scanned the code to get here.
    container.read(activeHostProvider.notifier).select(HostRef.parable(config.id));
    return true;
  });
}
