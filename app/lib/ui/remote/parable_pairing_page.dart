// 设置页的「扫描配对码」入口。
//
// 电脑上运行：
//   parable --port 7788 --bind 100.64.1.2 --allow-host 100.64.1.2 \
//           --token <固定token> --qr
// Parable 会在**终端里**用 Unicode 半块字符画一张二维码，内容是
//   parable://connect?host=…&port=…&token=…&name=…
// 本页扫到它后把主机存好（token 进 keystore），然后切过去连上。

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../links/parable_links.dart' show ParablePairingLink;
import '../../remote/parable/parable_host_config.dart';
import '../../state/hosts_state.dart' show HostRef, activeHostProvider;
import '../../state/parable_hosts_state.dart';
import 'parable_host_form.dart' show ParableScannerPage;

/// 扫 Parable 配对码，保存主机并连接。
class ParablePairingPage extends ConsumerStatefulWidget {
  const ParablePairingPage({super.key});

  @override
  ConsumerState<ParablePairingPage> createState() => _ParablePairingPageState();
}

class _ParablePairingPageState extends ConsumerState<ParablePairingPage> {
  Future<void> _scan() async {
    final uri = await Navigator.of(context).push<Uri>(
      MaterialPageRoute(builder: (_) => const ParableScannerPage()),
    );
    if (uri == null || !mounted) return;
    final link = ParablePairingLink.parse(uri);
    if (link == null) return;

    final hosts = ref.read(parableHostsProvider.notifier);
    final existing = ref.read(parableHostsProvider).hosts.where((h) => h.host == link.host).firstOrNull;
    final config = ParableHostConfig(
      id: existing?.id ?? hosts.newId(),
      name: link.name ?? existing?.name ?? link.host,
      host: link.host,
      port: link.port ?? 7788,
      workspace: existing?.workspace,
    );
    await hosts.save(config, token: link.token);
    if (!mounted) return;
    // 切过去：连接控制器会建 ParableHostLink 并连上。
    ref.read(activeHostProvider.notifier).select(HostRef.parable(config.id));
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('扫描配对码')),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.qr_code_scanner, size: 72),
              const SizedBox(height: 20),
              const Text(
                '扫描电脑终端里 Parable 打印的二维码',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 17),
              ),
              const SizedBox(height: 10),
              const Text(
                '在电脑上运行 parable --qr，终端会出现一张二维码。'
                '扫它就能把地址和令牌填进手机，不用手输。',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 28),
              FilledButton(
                onPressed: _scan,
                child: const Text('打开相机'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
