// 添加 Parable 主机: the computer runs `parable --bind … --qr` and prints a
// QR code carrying a deep link (`parable://connect?host=…&port=…&token=…`).
// The phone can scan that code or type the address and token by hand.
//
// The token is the only secret: it goes to the keystore, never to
// SharedPreferences.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../remote/parable/parable_host_config.dart';
import '../../state/parable_hosts_state.dart';
import '../providers/provider_widgets.dart' show FormFieldBlock, FormFieldGroup;
import '../settings/settings_widgets.dart';
import '../shell/page_frame.dart';

/// Add or edit a Parable host.
class ParableHostFormPage extends ConsumerStatefulWidget {
  const ParableHostFormPage({super.key, this.existing});

  /// Null to add a new host.
  final ParableHostConfig? existing;

  @override
  ConsumerState<ParableHostFormPage> createState() => _ParableHostFormPageState();
}

class _ParableHostFormPageState extends ConsumerState<ParableHostFormPage> {
  late final String _id = widget.existing?.id ?? ref.read(parableHostsProvider.notifier).newId();
  late final _name = TextEditingController(text: widget.existing?.name ?? '');
  late final _host = TextEditingController(text: widget.existing?.host ?? '');
  late final _port = TextEditingController(text: '${widget.existing?.port ?? 7788}');
  late final _workspace = TextEditingController(text: widget.existing?.workspace ?? '');
  final _token = TextEditingController();
  bool _saving = false;
  bool _obscure = true;
  String? _hostError;
  String? _portError;
  String? _formError;

  @override
  void dispose() {
    _name.dispose();
    _host.dispose();
    _port.dispose();
    _workspace.dispose();
    _token.dispose();
    super.dispose();
  }

  /// Fills the form from a `parable://connect?…` deep link.
  void _applyLink(Uri uri) {
    final host = uri.queryParameters['host'];
    final port = uri.queryParameters['port'];
    final token = uri.queryParameters['token'];
    final name = uri.queryParameters['name'];
    setState(() {
      if (host != null && host.isNotEmpty) _host.text = host;
      if (port != null && port.isNotEmpty) _port.text = port;
      if (token != null && token.isNotEmpty) _token.text = token;
      if (name != null && name.isNotEmpty && _name.text.isEmpty) _name.text = name;
      _formError = null;
    });
  }

  Future<void> _scan() async {
    final uri = await Navigator.of(context).push<Uri>(
      MaterialPageRoute(builder: (_) => const ParableScannerPage()),
    );
    if (uri == null || !mounted) return;
    _applyLink(uri);
  }

  Future<void> _save() async {
    final host = _host.text.trim();
    final port = int.tryParse(_port.text.trim());
    setState(() {
      _hostError = host.isEmpty ? '请填写电脑的地址' : null;
      _portError = (port == null || port <= 0 || port > 65535) ? '端口不合法' : null;
      _formError = null;
    });
    if (_hostError != null || _portError != null) return;

    setState(() => _saving = true);
    final config = ParableHostConfig(
      id: _id,
      name: _name.text.trim().isEmpty ? host : _name.text.trim(),
      host: host,
      port: port!,
      workspace: _workspace.text.trim().isEmpty ? null : _workspace.text.trim(),
    );
    final token = _token.text.trim();
    final ok = await ref.read(parableHostsProvider.notifier).save(
          config,
          // An empty token on edit keeps the stored one.
          token: token.isEmpty && widget.existing != null ? null : token,
        );
    if (!mounted) return;
    setState(() => _saving = false);
    if (!ok) {
      setState(() => _formError = '保存失败');
      return;
    }
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final editing = widget.existing != null;
    return AppPage.list(
      title: editing ? '编辑 Parable' : '添加 Parable',
      subtitle: editing ? null : const Text('在电脑上运行 Parable，然后用这里的信息连接它。'),
      children: [
        SettingsSection(
          title: '连接信息',
          children: [
            FormFieldGroup(
              children: [
                FormFieldBlock(
                  label: '电脑地址',
                  error: _hostError,
                  helper: '运行 Parable 的那台电脑，IP 或主机名',
                  child: TextField(
                    controller: _host,
                    keyboardType: TextInputType.url,
                    autocorrect: false,
                    textInputAction: TextInputAction.next,
                    decoration: InputDecoration(
                      hintText: '100.64.1.2',
                      error: _hostError == null ? null : const SizedBox.shrink(),
                    ),
                  ),
                ),
                FormFieldBlock(
                  label: '端口',
                  error: _portError,
                  helper: 'Parable 启动横幅里的端口',
                  child: TextField(
                    controller: _port,
                    keyboardType: TextInputType.number,
                    textInputAction: TextInputAction.next,
                    decoration: InputDecoration(
                      hintText: '7788',
                      error: _portError == null ? null : const SizedBox.shrink(),
                    ),
                  ),
                ),
                FormFieldBlock(
                  label: '名称',
                  helper: '给自己看的名字',
                  child: TextField(
                    controller: _name,
                    textInputAction: TextInputAction.next,
                    decoration: const InputDecoration(hintText: '我的电脑'),
                  ),
                ),
                FormFieldBlock(
                  label: '令牌',
                  helper: 'Parable 启动时打印的 token，或扫二维码自动填',
                  trailing: IconButton(
                    onPressed: _scan,
                    icon: const Icon(Icons.qr_code_scanner),
                    tooltip: '扫描配对码',
                  ),
                  child: TextField(
                    controller: _token,
                    obscureText: _obscure,
                    autocorrect: false,
                    textInputAction: TextInputAction.done,
                    decoration: InputDecoration(
                      hintText: '从二维码或启动横幅里复制',
                      suffixIcon: IconButton(
                        onPressed: () => setState(() => _obscure = !_obscure),
                        icon: Icon(_obscure ? Icons.visibility_off : Icons.visibility),
                      ),
                    ),
                  ),
                ),
                FormFieldBlock(
                  label: '工作目录',
                  helper: '留空则用 Parable 自己的目录',
                  child: TextField(
                    controller: _workspace,
                    autocorrect: false,
                    decoration: const InputDecoration(hintText: r'C:\projects\my-app'),
                  ),
                ),
              ],
            ),
          ],
        ),
        if (_formError != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(SettingsMetrics.inset, 14, SettingsMetrics.inset, 0),
            child: Text(_formError!, style: TextStyle(color: theme.colorScheme.error)),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(SettingsMetrics.inset, 20, SettingsMetrics.inset, 0),
          child: FilledButton(
            onPressed: _saving ? null : _save,
            child: Text(_saving ? '保存中…' : '保存'),
          ),
        ),
      ],
    );
  }
}

/// Reads the `parable://connect?…` code the computer printed.
class ParableScannerPage extends StatefulWidget {
  const ParableScannerPage({super.key});

  @override
  State<ParableScannerPage> createState() => _ParableScannerPageState();
}

class _ParableScannerPageState extends State<ParableScannerPage> {
  bool _done = false;

  void _onCode(String raw) {
    if (_done) return;
    final uri = parseParableLink(raw);
    if (uri == null) return;
    _done = true;
    Navigator.of(context).pop(uri);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('扫描配对码')),
      body: Stack(
        fit: StackFit.expand,
        children: [
          MobileScanner(
            onDetect: (capture) {
              for (final barcode in capture.barcodes) {
                final raw = barcode.rawValue;
                if (raw != null) _onCode(raw);
              }
            },
          ),
          Center(
            child: Container(
              width: 240,
              height: 240,
              decoration: BoxDecoration(
                border: Border.all(color: Colors.white70, width: 2),
                borderRadius: BorderRadius.circular(16),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 48,
            child: Text(
              '把电脑终端里 Parable 打印的二维码对准这里',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Colors.white,
                shadows: [Shadow(blurRadius: 6, color: Colors.black54)],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// A parsed Parable pairing link.
class ParableLink {
  const ParableLink({required this.host, required this.port, required this.token});

  final String host;
  final int? port;
  final String token;
}

/// Parses the deep link Parable prints: `parable://connect?host=…&port=…&token=…`.
///
/// Returns null for anything that is not a Parable pairing link.
ParableLink? parseParableLink(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null || uri.scheme != 'parable' || uri.host != 'connect') return null;
  final host = uri.queryParameters['host'];
  final token = uri.queryParameters['token'];
  if (host == null || host.isEmpty || token == null || token.isEmpty) return null;
  final port = int.tryParse(uri.queryParameters['port'] ?? '');
  return ParableLink(host: host, port: port, token: token);
}
