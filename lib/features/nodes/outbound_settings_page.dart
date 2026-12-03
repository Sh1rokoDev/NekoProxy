import 'package:material_ui/material_ui.dart';

import '../../app/header_fade.dart';
import '../../app/widgets.dart';
import '../../domain/config_compiler.dart';
import '../../domain/models.dart';
import '../../state/app_controller.dart';

enum _Preset { proxy, wireGuard, chain, split }

class OutboundSettingsPage extends StatefulWidget {
  const OutboundSettingsPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<OutboundSettingsPage> createState() => _OutboundSettingsPageState();
}

class _OutboundSettingsPageState extends State<OutboundSettingsPage> {
  late _Preset _preset;
  String? _wireGuard;
  String? _proxy;
  String? _error;
  bool _auto = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final snapshot = widget.controller.snapshot;
    _preset = switch (snapshot.outboundMode) {
      OutboundMode.proxy => _Preset.proxy,
      OutboundMode.wireGuard =>
        snapshot.wireGuardSplit ? _Preset.split : _Preset.wireGuard,
      OutboundMode.wireGuardProxy => _Preset.chain,
    };
    _wireGuard = snapshot.wireGuardProfileId;
    _proxy = snapshot.settings.manualNodeId;
    _auto = snapshot.settings.selectionMode == SelectionMode.auto;
  }

  Future<void> _apply() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.controller.saveRoutingPreset(
        mode: switch (_preset) {
          _Preset.proxy => OutboundMode.proxy,
          _Preset.wireGuard || _Preset.split => OutboundMode.wireGuard,
          _Preset.chain => OutboundMode.wireGuardProxy,
        },
        split: _preset == _Preset.split,
        wireGuardId: _wireGuard,
        selection: _auto ? SelectionMode.auto : SelectionMode.manual,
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
    final hasWg = _preset != _Preset.proxy;
    final hasProxy = _preset == _Preset.proxy || _preset == _Preset.chain;
    final nodes = ConfigCompiler.ruleTargetNodes(snapshot).toList();
    final profiles = snapshot.wireGuardProfiles;
    final wireGuard = profiles.any((item) => item.id == _wireGuard)
        ? _wireGuard
        : null;
    final proxy = nodes.any((item) => item.id == _proxy)
        ? _proxy
        : nodes.firstOrNull?.id;
    final editable = !_saving && !snapshot.useCustomConfig && !controller.busy;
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
                  DropdownButtonFormField<_Preset>(
                    initialValue: _preset,
                    decoration: const InputDecoration(labelText: '路径预设'),
                    items: const [
                      DropdownMenuItem(
                        value: _Preset.proxy,
                        child: Text('仅 sing-box'),
                      ),
                      DropdownMenuItem(
                        value: _Preset.wireGuard,
                        child: Text('仅 WireGuard'),
                      ),
                      DropdownMenuItem(
                        value: _Preset.chain,
                        child: Text('WireGuard → sing-box'),
                      ),
                      DropdownMenuItem(
                        value: _Preset.split,
                        child: Text('WireGuard 部分网段'),
                      ),
                    ],
                    onChanged: editable
                        ? (value) => setState(() => _preset = value ?? _preset)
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
                          ? (value) => setState(() => _wireGuard = value)
                          : null,
                    ),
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
                  Text(switch (_preset) {
                    _Preset.proxy => '国内路径 · 物理直连 / 代理路径 · sing-box',
                    _Preset.wireGuard => '国内路径及代理路径 · WireGuard',
                    _Preset.chain =>
                      '国内路径 · WireGuard / 代理路径 · WireGuard → sing-box',
                    _Preset.split => '指定网段 · WireGuard / 其余流量 · 物理直连',
                  }),
                  if (snapshot.settings.splitMode == SplitMode.direct)
                    const Text('当前为直连模式，预设将在切回规则或全局时生效。'),
                  if (_preset == _Preset.split &&
                      snapshot.settings.splitMode == SplitMode.global)
                    const Text('部分网段仅在规则模式生效。全局模式使用 WireGuard。'),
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
                        ? _apply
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
