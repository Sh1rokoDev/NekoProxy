import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../app/header_fade.dart';
import '../../app/widgets.dart';
import '../../domain/config_compiler.dart';
import '../../domain/models.dart';
import '../../state/app_controller.dart';

class OutboundSettingsPage extends StatefulWidget {
  const OutboundSettingsPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<OutboundSettingsPage> createState() => _OutboundSettingsPageState();
}

class _OutboundSettingsPageState extends State<OutboundSettingsPage> {
  late OutboundMode _preset;
  late final TextEditingController _networks;
  late bool _scoped;
  String? _wireGuard;
  String? _proxy;
  String? _error;
  bool _auto = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final snapshot = widget.controller.snapshot;
    _preset = snapshot.outboundMode;
    _scoped = snapshot.wireGuardNetworks != null;
    _networks = TextEditingController(
      text: snapshot.wireGuardNetworks?.join('\n'),
    );
    _wireGuard = snapshot.wireGuardProfileId;
    _proxy = snapshot.settings.manualNodeId;
    _auto = snapshot.settings.selectionMode == SelectionMode.auto;
  }

  @override
  void dispose() {
    _networks.dispose();
    super.dispose();
  }

  void _chooseProfile(String? id) {
    _wireGuard = id;
    _error = null;
    if (_scoped || _networks.text.isNotEmpty || id == null) return;
    final profile = widget.controller.snapshot.wireGuardProfile;
    if (profile?.id == id) return;
    try {
      final selected = widget.controller.snapshot.wireGuardProfiles
          .singleWhere((item) => item.id == id)
          .parse();
      if (!selected.coversInterfaceFamilies) {
        _scoped = true;
        _networks.text = selected.usableAllowedIps.join('\n');
      }
    } on FormatException catch (error) {
      _error = error.message;
    }
  }

  Future<void> _apply({required bool protectionChange}) async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      if (protectionChange &&
          !await confirmDialog(
            context,
            title: '允许网段外流量走物理网络？',
            message:
                '启用指定网段后，此预设将停用 Windows WireGuard 断网保护。网段内的连接仍要求通过 WireGuard。',
            confirmLabel: '应用指定网段',
          )) {
        return;
      }
      if (!mounted) return;
      await widget.controller.saveRoutingPreset(
        mode: _preset,
        wireGuardNetworks: _scoped ? splitRuleValues(_networks.text) : null,
        wireGuardId: _wireGuard,
        selection: _preset != OutboundMode.wireGuard && _auto
            ? SelectionMode.auto
            : SelectionMode.manual,
        proxyNodeId: _proxy,
      );
      if (mounted) Navigator.of(context).pop();
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) => _buildPreset(context),
  );

  Widget _buildPreset(BuildContext context) {
    final controller = widget.controller;
    final snapshot = controller.snapshot;
    final hasWg = _preset != OutboundMode.proxy;
    final hasProxy = _preset != OutboundMode.wireGuard;
    final nodes = ConfigCompiler.ruleTargetNodes(snapshot).toList();
    final profiles = snapshot.wireGuardProfiles;
    final wireGuard = profiles.any((item) => item.id == _wireGuard)
        ? _wireGuard
        : null;
    final proxy = nodes.any((item) => item.id == _proxy)
        ? _proxy
        : nodes.firstOrNull?.id;
    final editable = !_saving && !snapshot.useCustomConfig && !controller.busy;
    final dns = snapshot.settings.dnsOrDefault;
    final mode = snapshot.settings.splitMode;
    final domesticPath = !hasWg
        ? '物理直连'
        : _scoped
        ? '网段内 WG，网段外物理直连'
        : 'WireGuard';
    final proxyPath = switch (_preset) {
      OutboundMode.proxy => 'sing-box',
      OutboundMode.wireGuard => domesticPath,
      OutboundMode.wireGuardProxy =>
        _scoped ? '第二跳网段内经 WG，网段外经物理网络' : 'WireGuard → sing-box',
    };
    WireGuardConfig? selectedProfile;
    if (hasWg && wireGuard != null) {
      try {
        selectedProfile = profiles
            .singleWhere((item) => item.id == wireGuard)
            .parse();
      } on FormatException {
        // The profile remains selectable so the validation message can be shown on apply.
      }
    }
    final allowedIps = selectedProfile?.usableAllowedIps;
    final protectionConflict =
        Platform.isWindows &&
        snapshot.settings.tunEnabled &&
        _preset == OutboundMode.wireGuard &&
        _scoped &&
        (selectedProfile?.windowsProtection ?? false);
    return HeaderScaffold(
      title: const Text('路径预设'),
      body: (inset) => ListView(
        padding: EdgeInsets.fromLTRB(24, inset, 24, 24),
        children: [
          SectionCard(
            title: '默认路径',
            child: Material(
              type: MaterialType.transparency,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 12,
                children: [
                  DropdownButtonFormField<OutboundMode>(
                    initialValue: _preset,
                    decoration: const InputDecoration(labelText: '路径预设'),
                    items: const [
                      DropdownMenuItem(
                        value: OutboundMode.proxy,
                        child: Text('仅 sing-box'),
                      ),
                      DropdownMenuItem(
                        value: OutboundMode.wireGuard,
                        child: Text('仅 WireGuard'),
                      ),
                      DropdownMenuItem(
                        value: OutboundMode.wireGuardProxy,
                        child: Text('WireGuard → sing-box'),
                      ),
                    ],
                    onChanged: editable
                        ? (value) => setState(() {
                            _preset = value ?? _preset;
                            if (_preset == OutboundMode.wireGuard) {
                              _auto = false;
                            }
                          })
                        : null,
                  ),
                  if (hasWg)
                    DropdownButtonFormField<String>(
                      initialValue: wireGuard,
                      isExpanded: true,
                      decoration: InputDecoration(
                        labelText: hasProxy
                            ? '第一跳 · WireGuard'
                            : 'WireGuard 配置',
                      ),
                      items: [
                        for (final profile in profiles)
                          DropdownMenuItem(
                            value: profile.id,
                            child: Text(
                              profile.name,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: editable
                          ? (value) => setState(() => _chooseProfile(value))
                          : null,
                    ),
                  if (hasWg) ...[
                    DropdownButtonFormField<bool>(
                      key: ValueKey(_scoped),
                      initialValue: _scoped,
                      decoration: const InputDecoration(
                        labelText: 'WireGuard 代理网段',
                      ),
                      items: const [
                        DropdownMenuItem(value: false, child: Text('全部')),
                        DropdownMenuItem(value: true, child: Text('指定网段')),
                      ],
                      onChanged: editable
                          ? (value) =>
                                setState(() => _scoped = value ?? _scoped)
                          : null,
                    ),
                    if (_scoped) ...[
                      TextField(
                        controller: _networks,
                        enabled: editable,
                        minLines: 2,
                        maxLines: 6,
                        decoration: const InputDecoration(
                          labelText: 'IPv4 / IPv6 网段',
                          hintText: '10.20.0.0/16，支持每行一个网段',
                        ),
                      ),
                      TextButton(
                        onPressed: !editable || allowedIps == null
                            ? null
                            : () {
                                _networks.text = allowedIps.join('\n');
                              },
                        child: const Text('从 AllowedIPs 填入'),
                      ),
                      Text(
                        hasProxy
                            ? '单跳检查目标 IP，双跳检查 sing-box 服务端 IP。缺少可用的隧道引导时，启动解析使用物理网络。'
                            : '连接与 DNS 分别检查实际拨号 IP。缺少可用的隧道引导时，启动解析使用物理网络。',
                      ),
                      if (protectionConflict)
                        const Text('网段外需要物理出口，此预设将停用 Windows WireGuard 断网保护。'),
                    ] else if (selectedProfile?.coversAllRoutingNetworks ==
                        false)
                      const Text('此配置的 AllowedIPs 或接口地址族覆盖有限，超出范围的 WG 连接将失败。'),
                  ],
                  if (hasProxy) ...[
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('自动选择代理节点'),
                      value: _auto,
                      onChanged: editable
                          ? (value) => setState(() => _auto = value)
                          : null,
                    ),
                    if (!_auto)
                      DropdownButtonFormField<String>(
                        initialValue: proxy,
                        isExpanded: true,
                        decoration: InputDecoration(
                          labelText: hasWg ? '第二跳 · sing-box' : 'sing-box 节点',
                        ),
                        items: [
                          for (final node in nodes)
                            DropdownMenuItem(
                              value: node.id,
                              child: Text(
                                node.name,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                        ],
                        onChanged: editable
                            ? (value) => setState(() => _proxy = value)
                            : null,
                      ),
                  ],
                  if (mode == SplitMode.direct)
                    Text(
                      '当前直连 · 物理网络\nDNS · ${dns.directServer}\n切换到规则或全局时启用此预设。',
                    )
                  else ...[
                    if (mode == SplitMode.rule)
                      Text('国内路径 · $domesticPath\nDNS · ${dns.directServer}'),
                    Text('代理路径 · $proxyPath\nDNS · ${dns.proxyServer}'),
                  ],
                  if (_error case final message?)
                    Text(
                      message,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  if (widget.controller.running) const Text('应用路径会重新连接。'),
                  FilledButton(
                    onPressed:
                        editable &&
                            (!hasWg || wireGuard != null) &&
                            (!hasProxy || nodes.isNotEmpty)
                        ? () => _apply(
                            protectionChange:
                                protectionConflict &&
                                (snapshot.wireGuardNetworks == null ||
                                    snapshot.outboundMode != _preset),
                          )
                        : null,
                    child: const Text('应用路径'),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
