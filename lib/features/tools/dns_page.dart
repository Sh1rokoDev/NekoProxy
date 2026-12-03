import 'package:material_ui/material_ui.dart';

import '../../app/app_scope.dart';
import '../../app/header_fade.dart';
import '../../app/widgets.dart';
import '../../app/theme.dart';
import '../../domain/models.dart';
import '../../state/app_controller.dart';

typedef _DnsTestResult = ({
  List<(String, String)> fields,
  String? warning,
  String? error,
});

class DnsPage extends StatefulWidget {
  const DnsPage({super.key});

  @override
  State<DnsPage> createState() => _DnsPageState();
}

class _DnsPageState extends State<DnsPage> {
  late final DnsSettings _draft;
  final _direct = TextEditingController();
  final _proxy = TextEditingController();
  final _timeout = TextEditingController();
  final _directIp = TextEditingController();
  final _proxyIp = TextEditingController();
  final _bootstrap = TextEditingController();
  final _bootstrapIp = TextEditingController();
  final _nodeBootstrap = TextEditingController();
  final _nodeBootstrapIp = TextEditingController();
  final _bootstrapBackup = TextEditingController();
  final _nodeBootstrapBackup = TextEditingController();
  final _directBackup = TextEditingController();
  final _proxyBackup = TextEditingController();
  final _testHost = TextEditingController();
  _DnsTestResult? _testResult;
  bool _testing = false;
  bool _saving = false;
  bool _initialized = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialized) return;
    _initialized = true;
    final settings = AppScope.read(context).settings.dnsOrDefault;
    _draft = DnsSettings.fromJson(settings.toJson());
    _load(_draft);
  }

  void _load(DnsSettings settings) {
    _direct.text = settings.directServer;
    _proxy.text = settings.proxyServer;
    _timeout.text = settings.timeout;
    _directIp.text = settings.directAddress;
    _proxyIp.text = settings.proxyAddress;
    _bootstrap.text = settings.bootstrapServerOverride;
    _bootstrapIp.text = settings.bootstrapAddress;
    _nodeBootstrap.text = settings.nodeBootstrapServer;
    _nodeBootstrapIp.text = settings.nodeBootstrapAddress;
    _bootstrapBackup.text = settings.bootstrapBackup;
    _nodeBootstrapBackup.text = settings.nodeBootstrapBackup;
    _directBackup.text = settings.directBackup;
    _proxyBackup.text = settings.proxyBackup;
  }

  @override
  void dispose() {
    _direct.dispose();
    _proxy.dispose();
    _timeout.dispose();
    _directIp.dispose();
    _proxyIp.dispose();
    _bootstrap.dispose();
    _bootstrapIp.dispose();
    _nodeBootstrap.dispose();
    _nodeBootstrapIp.dispose();
    _bootstrapBackup.dispose();
    _nodeBootstrapBackup.dispose();
    _directBackup.dispose();
    _proxyBackup.dispose();
    _testHost.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = AppScope.of(context);
    final editable =
        controller.dnsSettingsManaged &&
        !controller.busy &&
        !_testing &&
        !_saving;
    return HeaderScaffold(
      title: const Text('路径解析器与诊断'),
      bottomActions: [
        FloatingActionButton.extended(
          heroTag: null,
          onPressed: editable ? () => _save(controller) : null,
          icon: const Icon(Icons.save_outlined),
          label: const Text('保存并应用'),
        ),
      ],
      body: (headerInset) => Builder(
        builder: (context) => SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            24,
            headerInset,
            24,
            24 + MediaQuery.paddingOf(context).bottom,
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                maxWidth: HeaderScaffold.defaultContentWidth,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!controller.dnsSettingsManaged)
                    const Padding(
                      padding: EdgeInsets.only(bottom: 16),
                      child: Text('当前由完整自定义配置管理 DNS。'),
                    ),
                  SectionCard(
                    title: '解析服务器',
                    icon: Icons.travel_explore_rounded,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _settingField(
                          _direct,
                          '国内路径 DNS',
                          enabled: editable,
                          hint: 'WireGuard 路径可填写 local，使用配置中的 DNS',
                        ),
                        _settingField(_proxy, '代理路径 DNS', enabled: editable),
                        if (controller.activeWireGuard != null)
                          Wrap(
                            spacing: 8,
                            children: [
                              if (controller.settings.splitMode ==
                                  SplitMode.rule)
                                TextButton(
                                  onPressed: editable
                                      ? () => setState(() {
                                          _direct.text = 'local';
                                          _directIp.clear();
                                        })
                                      : null,
                                  child: const Text('国内路径使用 WG 配置中的 DNS'),
                                ),
                              if (controller.outboundMode ==
                                  OutboundMode.wireGuard)
                                TextButton(
                                  onPressed: editable
                                      ? () => setState(() {
                                          _proxy.text = 'local';
                                          _proxyIp.clear();
                                        })
                                      : null,
                                  child: const Text('代理路径使用 WG 配置中的 DNS'),
                                ),
                            ],
                          ),
                        DropdownButtonFormField<String>(
                          isExpanded: true,
                          borderRadius: appMenuRadius,
                          dropdownColor: Theme.of(context).popupMenuTheme.color,
                          initialValue: _draft.strategy,
                          decoration: const InputDecoration(
                            labelText: '域名解析策略',
                          ),
                          items: const [
                            DropdownMenuItem(
                              value: 'prefer_ipv4',
                              child: Text('优先 IPv4'),
                            ),
                            DropdownMenuItem(
                              value: 'prefer_ipv6',
                              child: Text('优先 IPv6'),
                            ),
                            DropdownMenuItem(
                              value: 'ipv4_only',
                              child: Text('仅 IPv4'),
                            ),
                            DropdownMenuItem(
                              value: 'ipv6_only',
                              child: Text('仅 IPv6'),
                            ),
                          ],
                          onChanged: editable
                              ? (value) {
                                  if (value != null) {
                                    setState(() => _draft.strategy = value);
                                  }
                                }
                              : null,
                        ),
                        const SizedBox(height: 12),
                        _settingField(_timeout, '单次查询超时', enabled: editable),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  _bootstrapCard(context, editable: editable),
                  const SizedBox(height: 16),
                  SectionCard(
                    title: '行为',
                    icon: Icons.settings_suggest_outlined,
                    child: Column(
                      children: [
                        SwitchRow(
                          title: '协议嗅探',
                          value: _draft.sniff,
                          enabled: editable,
                          onChanged: (value) =>
                              setState(() => _draft.sniff = value),
                        ),
                        SwitchRow(
                          title: 'DNS 反向映射',
                          value: _draft.reverseMapping,
                          enabled: editable,
                          onChanged: (value) =>
                              setState(() => _draft.reverseMapping = value),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  _testCard(controller),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _bootstrapCard(BuildContext context, {required bool editable}) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    const shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.all(Radius.circular(16)),
    );

    Widget field(
      TextEditingController controller,
      String label, [
      String? hint,
    ]) => _settingField(controller, label, enabled: editable, hint: hint);

    return SectionCard(
      padding: EdgeInsets.zero,
      child: ListTileTheme.merge(
        horizontalTitleGap: 8,
        minLeadingWidth: 18,
        child: ExpansionTile(
          shape: shape,
          collapsedShape: shape,
          tilePadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
          childrenPadding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
          expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
          leading: Icon(
            Icons.dns_outlined,
            size: 18,
            color: colors.onSurfaceVariant,
          ),
          title: Text('引导解析', style: theme.textTheme.titleMedium),
          subtitle: Text(
            'DNS 服务器与代理节点的域名解析',
            style: theme.textTheme.bodySmall?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
          children: [
            const Divider(),
            const SizedBox(height: 16),
            LayoutBuilder(
              builder: (context, constraints) {
                const fieldGap = 12.0;
                final availableWidth = constraints.maxWidth;
                final minimumFieldWidth = MediaQuery.textScalerOf(context)
                    .scale(260);
                final fieldWidth =
                    availableWidth >= 2 * minimumFieldWidth + fieldGap
                    ? (availableWidth - fieldGap) / 2
                    : availableWidth;

                Widget group(String title, List<Widget> fields) => Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: theme.textTheme.titleSmall),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: fieldGap,
                      children: [
                        for (final input in fields)
                          SizedBox(width: fieldWidth, child: input),
                      ],
                    ),
                  ],
                );

                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    group('引导服务器', [
                      field(_bootstrap, 'DNS 服务器域名解析', '留空时自动发现'),
                      field(_bootstrapIp, '引导 DNS 的连接 IP', '引导 DNS 使用域名时必填'),
                      field(_nodeBootstrap, '代理节点域名解析', '留空时复用 DNS 引导'),
                      field(_nodeBootstrapIp, '节点解析服务器的连接 IP'),
                    ]),
                    const SizedBox(height: 8),
                    group('上游 DNS 连接 IP', [
                      field(_directIp, '直连 DNS 的连接 IP', '选填，仍使用原域名验证证书'),
                      field(_proxyIp, '代理 DNS 的连接 IP', '选填，仍使用原域名验证证书'),
                    ]),
                    const SizedBox(height: 8),
                    group('备用服务器', [
                      field(_bootstrapBackup, '备用 DNS 引导', '选填，须使用 IP 地址'),
                      field(_nodeBootstrapBackup, '备用节点引导', '选填，须使用 IP 地址'),
                      field(_directBackup, '备用直连 DNS'),
                      field(_proxyBackup, '备用代理 DNS'),
                    ]),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _testCard(AppController controller) {
    final query = controller.canTestDns && !_testing && !_saving
        ? () => _test(controller)
        : null;
    final hint = controller.running
        ? '查询使用当前连接的 DNS 配置。'
        : controller.snapshot.useCustomConfig
        ? '连接完整自定义配置后可查询 DNS。'
        : null;
    return SectionCard(
      title: '测试 DNS',
      icon: Icons.network_check_rounded,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide =
              constraints.maxWidth >=
              240 + MediaQuery.textScalerOf(context).scale(144);
          final input = TextField(
            controller: _testHost,
            decoration: const InputDecoration(labelText: '测试域名'),
            onSubmitted: query == null ? null : (_) => query(),
          );
          final button = OutlinedButton(
            onPressed: query,
            style: OutlinedButton.styleFrom(minimumSize: const Size(104, 48)),
            child: Text(_testing ? '正在查询…' : '查询'),
          );
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (wide)
                Row(
                  children: [
                    Expanded(child: input),
                    const SizedBox(width: 12),
                    button,
                  ],
                )
              else ...[
                input,
                const SizedBox(height: 12),
                button,
              ],
              if (hint != null) ...[const SizedBox(height: 12), Text(hint)],
              if (_testResult case final result?
                  when result.fields.isNotEmpty ||
                      result.warning != null ||
                      result.error != null) ...[
                const SizedBox(height: 16),
                const Divider(height: 1),
                const SizedBox(height: 16),
                _DnsTestDetails(result: result, wide: wide),
              ],
            ],
          );
        },
      ),
    );
  }

  Future<void> _test(AppController controller) async {
    if (_testing || _saving || !controller.canTestDns) return;
    final host = _testHost.text;
    setState(() {
      _testing = true;
      _testResult = null;
    });
    try {
      final result = await controller.testDns(host);
      if (!mounted) return;
      final rules = controller.snapshot.rules;
      final ruleIndex = (result.rule ?? 0) - 1;
      final rule = result.ruleId == null
          ? ruleIndex >= 0 && ruleIndex < rules.length
                ? rules[ruleIndex]
                : null
          : rules.where((item) => item.id == result.ruleId).firstOrNull;
      final error = result.error;
      final ruleMode = controller.settings.splitMode == SplitMode.rule;
      setState(
        () => _testResult = (
          fields: [
            if (result.outbound case final outbound?)
              (
                '出口节点',
                [
                  for (final hop in result.detours.reversed)
                    if (hop != outbound) controller.dnsOutboundLabel(hop),
                  controller.dnsOutboundLabel(outbound),
                ].join(' → '),
              ),
            if (result.server case final server?)
              ('服务器', _probeServerLabel(server, rule)),
            if (result.upstreamAddress case final address?)
              ('上游连接 IP', address),
            if (result.wireGuardAddress case final address?) ...[
              ('网段判定 IP', address),
              (
                '网段判定',
                switch (result.wireGuardPath) {
                  'wireguard' => '经 WireGuard 拨号',
                  'physical' => '网段外，经物理网络拨号',
                  _ => '超出 WireGuard 代理网段或 AllowedIPs',
                },
              ),
            ],
            if (rule != null) ('命中规则', rule.name),
            if (result.addresses.isNotEmpty)
              ('解析地址', result.addresses.join('\n')),
          ],
          warning: ruleMode ? null : '当前模式使用默认路径的 DNS',
          error: error == null ? null : _probeMessage(result.stage, error),
        ),
      );
    } on Exception catch (error) {
      if (mounted) {
        setState(
          () =>
              _testResult = (fields: [], warning: null, error: _message(error)),
        );
      }
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Widget _settingField(
    TextEditingController field,
    String label, {
    required bool enabled,
    String? hint,
  }) => _field(
    field,
    label,
    hint: hint,
    enabled: enabled,
    onTapOutside: (_) => FocusManager.instance.primaryFocus?.unfocus(),
  );

  Future<void> _save(AppController controller) async {
    if (_saving || _testing || controller.busy) return;
    final current = controller.settings.dnsOrDefault;
    final next = DnsSettings.fromJson(_draft.toJson())
      ..directServer = _direct.text.trim()
      ..proxyServer = _proxy.text.trim()
      ..timeout = _timeout.text.trim()
      ..directAddress = _directIp.text.trim()
      ..proxyAddress = _proxyIp.text.trim()
      ..bootstrapServerOverride = _bootstrap.text.trim()
      ..bootstrapAddress = _bootstrapIp.text.trim()
      ..nodeBootstrapServer = _nodeBootstrap.text.trim()
      ..nodeBootstrapAddress = _nodeBootstrapIp.text.trim()
      ..bootstrapBackup = _bootstrapBackup.text.trim()
      ..nodeBootstrapBackup = _nodeBootstrapBackup.text.trim()
      ..directBackup = _directBackup.text.trim()
      ..proxyBackup = _proxyBackup.text.trim();
    setState(() => _saving = true);
    try {
      await controller.updateDns((_) => next);
      if (!mounted) return;
      if (!identical(current, controller.settings.dnsOrDefault)) {
        _testResult = null;
      }
      _showMessage('DNS 设置已保存');
    } catch (error) {
      if (mounted) {
        _showMessage(error is Exception ? _message(error) : error.toString());
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }
}

class _DnsTestDetails extends StatelessWidget {
  const _DnsTestDetails({required this.result, required this.wide});

  final _DnsTestResult result;
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final labelStyle = theme.textTheme.bodyMedium?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final rows = [
      for (final (name, detail) in result.fields)
        (
          Text(name, style: labelStyle),
          SelectableText(
            detail,
            style: name == '出口节点'
                ? theme.textTheme.titleSmall
                : theme.textTheme.bodyMedium,
          ),
        ),
    ];
    return Semantics(
      liveRegion: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          if (wide && rows.isNotEmpty)
            Table(
              columnWidths: const {
                0: IntrinsicColumnWidth(),
                1: FlexColumnWidth(),
              },
              children: [
                for (final (index, (label, value)) in rows.indexed)
                  TableRow(
                    children: [
                      Padding(
                        padding: const EdgeInsetsDirectional.only(end: 16),
                        child: label,
                      ),
                      Padding(
                        padding: EdgeInsets.only(
                          bottom: index == rows.length - 1 ? 0 : 8,
                        ),
                        child: value,
                      ),
                    ],
                  ),
              ],
            )
          else
            for (final (label, value) in rows)
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 4,
                children: [label, value],
              ),
          if (result.error case final error?)
            SelectableText(
              error,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          if (result.warning case final warning?)
            SelectableText(
              warning,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.tertiary,
              ),
            ),
        ],
      ),
    );
  }
}

String _message(Exception error) =>
    error is FormatException ? error.message.toString() : error.toString();

String _probeMessage(String? stage, String error) => switch (stage) {
  'bootstrap' => '引导解析失败\n$error',
  'allowed_ips' => 'WireGuard 无法承载实际拨号地址，请检查 AllowedIPs 和地址族\n$error',
  'wireguard_connection' => '已选择 WireGuard 路径，拨号失败\n$error',
  'route' => '上游连接被流量规则阻断\n$error',
  'connection' => '当前出站连接失败\n$error',
  _ => error,
};

String _probeServerLabel(String tag, RoutingRule? rule) {
  final label =
      rule?.resolver?.server ??
      switch (rule?.target) {
        RuleTarget.direct || RuleTarget.physical => '国内路径 DNS',
        RuleTarget.proxy ||
        RuleTarget.wireGuard ||
        RuleTarget.node => '代理路径 DNS',
        _ =>
          tag.startsWith('dns-direct')
              ? '国内路径 DNS'
              : tag.startsWith('dns-proxy')
              ? '代理路径 DNS'
              : tag,
      };
  return tag.endsWith('-fallback') ? '$label 的备用服务器' : label;
}

Widget _field(
  TextEditingController controller,
  String label, {
  String? hint,
  bool enabled = true,
  TapRegionCallback? onTapOutside,
}) => Padding(
  padding: const EdgeInsets.only(bottom: 12),
  child: TextField(
    controller: controller,
    decoration: InputDecoration(labelText: label, hintText: hint),
    enabled: enabled,
    onTapOutside: onTapOutside,
  ),
);
