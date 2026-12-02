import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../../app/app_scope.dart';
import '../../app/dialogs.dart';
import '../../app/header_fade.dart';
import '../../app/widgets.dart';
import '../../app/theme.dart';
import '../../domain/dns_configuration.dart';
import '../../domain/models.dart';
import '../../state/app_controller.dart';

class DnsPage extends StatefulWidget {
  const DnsPage({super.key});

  @override
  State<DnsPage> createState() => _DnsPageState();
}

class _DnsPageState extends State<DnsPage> {
  late final TextEditingController _direct;
  late final TextEditingController _proxy;
  late final TextEditingController _timeout;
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
  final _strategyField = GlobalKey<FormFieldState<String>>();
  final _verifiedRules = <int, String>{};
  String? _testResult;
  bool _testing = false;
  bool _initialized = false;
  Future<bool>? _editTask;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialized) return;
    _initialized = true;
    final settings = AppScope.read(context).settings;
    _direct = TextEditingController();
    _proxy = TextEditingController();
    _timeout = TextEditingController();
    _load(settings.dnsOrDefault);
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
    final dns = controller.settings.dnsOrDefault;
    final editable =
        controller.dnsSettingsManaged && !controller.busy && !_testing;
    return HeaderScaffold(
      title: const Text('DNS'),
      body: (headerInset) => SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(24, headerInset, 24, 24),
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
                    child: Text('当前由完整自定义配置或独立 WireGuard 管理 DNS。'),
                  ),
                SectionCard(
                  title: '解析服务器',
                  icon: Icons.travel_explore_rounded,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _settingField(controller, _direct, '直连 DNS'),
                      _settingField(controller, _proxy, '代理 DNS'),
                      DropdownButtonFormField<String>(
                        borderRadius: appMenuRadius,
                        dropdownColor: Theme.of(context).popupMenuTheme.color,
                        key: _strategyField,
                        initialValue: dns.strategy,
                        decoration: const InputDecoration(labelText: '域名解析策略'),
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
                            ? (value) async {
                                if (value != null) {
                                  final saved = await _apply(
                                    controller,
                                    (next) => next..strategy = value,
                                  );
                                  if (!saved && mounted) {
                                    _strategyField.currentState?.reset();
                                  }
                                }
                              }
                            : null,
                      ),
                      const SizedBox(height: 12),
                      _settingField(controller, _timeout, '单次查询超时'),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                SectionCard(
                  title: '引导解析',
                  icon: Icons.dns_outlined,
                  child: Material(
                    type: MaterialType.transparency,
                    child: Focus(
                      canRequestFocus: false,
                      onFocusChange: (focused) {
                        if (!focused && mounted && !_testing) {
                          _applyText(controller);
                        }
                      },
                      child: ExpansionTile(
                        title: const Text('DNS 与节点域名解析'),
                        childrenPadding: const EdgeInsets.only(bottom: 8),
                        children: [
                          _settingField(
                            controller,
                            _bootstrap,
                            'DNS 服务器域名解析',
                            hint: '留空时自动发现',
                            commitOnBlur: false,
                          ),
                          _settingField(
                            controller,
                            _bootstrapIp,
                            '引导 DNS 的连接 IP',
                            hint: '引导 DNS 使用域名时必填',
                            commitOnBlur: false,
                          ),
                          _settingField(
                            controller,
                            _nodeBootstrap,
                            '代理节点域名解析',
                            hint: '留空时复用 DNS 引导',
                            commitOnBlur: false,
                          ),
                          _settingField(
                            controller,
                            _nodeBootstrapIp,
                            '节点解析服务器的连接 IP',
                            commitOnBlur: false,
                          ),
                          _settingField(
                            controller,
                            _directIp,
                            '直连 DNS 的连接 IP',
                            hint: '选填，仍使用原域名验证证书',
                          ),
                          _settingField(
                            controller,
                            _proxyIp,
                            '代理 DNS 的连接 IP',
                            hint: '选填，仍使用原域名验证证书',
                          ),
                          _settingField(
                            controller,
                            _bootstrapBackup,
                            '备用 DNS 引导',
                            hint: '选填，须使用 IP 地址',
                          ),
                          _settingField(
                            controller,
                            _nodeBootstrapBackup,
                            '备用节点引导',
                            hint: '选填，须使用 IP 地址',
                          ),
                          _settingField(controller, _directBackup, '备用直连 DNS'),
                          _settingField(controller, _proxyBackup, '备用代理 DNS'),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                SectionCard(
                  title: '行为',
                  icon: Icons.settings_suggest_outlined,
                  child: Column(
                    children: [
                      SwitchRow(
                        title: 'DNS 分流',
                        value: dns.dnsRouting,
                        enabled: editable,
                        onChanged: (value) => _apply(
                          controller,
                          (next) => next..dnsRouting = value,
                        ),
                      ),
                      SwitchRow(
                        title: 'DNS 遵循路由',
                        value:
                            dns.upstreamRouting ==
                            DnsUpstreamRouting.followRules,
                        enabled: editable,
                        onChanged: (value) => _apply(
                          controller,
                          (next) => next
                            ..upstreamRouting = value
                                ? DnsUpstreamRouting.followRules
                                : DnsUpstreamRouting.direct,
                        ),
                      ),
                      SwitchRow(
                        title: '协议嗅探',
                        value: dns.sniff,
                        enabled: editable,
                        onChanged: (value) =>
                            _apply(controller, (next) => next..sniff = value),
                      ),
                      SwitchRow(
                        title: 'DNS 反向映射',
                        value: dns.reverseMapping,
                        enabled: editable,
                        onChanged: (value) => _apply(
                          controller,
                          (next) => next..reverseMapping = value,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                _ruleCard(controller),
                const SizedBox(height: 16),
                SectionCard(
                  title: '测试 DNS',
                  icon: Icons.network_check_rounded,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _field(
                        _testHost,
                        '测试域名',
                        onSubmitted: controller.canTestDns && !_testing
                            ? () => _test(controller)
                            : null,
                      ),
                      if (!controller.running &&
                          controller.snapshot.useCustomConfig)
                        const Text('连接完整自定义配置后可查询 DNS。'),
                      Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: OutlinedButton(
                          onPressed: controller.canTestDns && !_testing
                              ? () => _test(controller)
                              : null,
                          child: Text(_testing ? '正在查询…' : '查询'),
                        ),
                      ),
                      if (_testResult case final message?)
                        SelectableText(message),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _ruleCard(AppController controller) {
    final dns = controller.settings.dnsOrDefault;
    final rules = dns.rules;
    final enabled =
        controller.dnsSettingsManaged && !controller.busy && !_testing;
    return SectionCard(
      title: '域名分流规则',
      icon: Icons.rule_rounded,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            dns.dnsRouting && controller.settings.splitMode == SplitMode.rule
                ? '按顺序匹配，首条命中后选用该 DNS。可用测试域名验证规则。'
                : '规则模式下开启 DNS 分流时生效。',
          ),
          for (final (index, rule) in rules.indexed)
            Material(
              type: MaterialType.transparency,
              child: ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  rule.value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  '${_matchLabel(rule.match)} · ${_targetLabel(rule.target)}'
                  '${rule.target == DnsTarget.custom ? ' · ${rule.server}' : ''}'
                  '${rule.enabled && _verifiedRules[index] != jsonEncode(rule.toJson()) ? ' · 未验证' : ''}',
                ),
                onTap: enabled ? () => _edit(controller, index: index) : null,
                trailing: PopupMenuButton<String>(
                  enabled: enabled,
                  tooltip: '域名规则操作',
                  onSelected: (action) {
                    switch (action) {
                      case 'edit':
                        _edit(controller, index: index);
                      case 'toggle':
                        _changeRules(
                          controller,
                          (rules) => rules[index] = DnsRule(
                            match: rule.match,
                            value: rule.value,
                            target: rule.target,
                            server: rule.server,
                            address: rule.address,
                            backup: rule.backup,
                            enabled: !rule.enabled,
                          ),
                        );
                      case 'up':
                        _changeRules(
                          controller,
                          (rules) =>
                              rules.insert(index - 1, rules.removeAt(index)),
                        );
                      case 'down':
                        _changeRules(
                          controller,
                          (rules) =>
                              rules.insert(index + 1, rules.removeAt(index)),
                        );
                      case 'delete':
                        _changeRules(
                          controller,
                          (rules) => rules.removeAt(index),
                        );
                    }
                  },
                  itemBuilder: (_) => [
                    const PopupMenuItem(value: 'edit', child: Text('编辑')),
                    PopupMenuItem(
                      value: 'toggle',
                      child: Text(rule.enabled ? '停用' : '启用'),
                    ),
                    PopupMenuItem(
                      value: 'up',
                      enabled: index > 0,
                      child: const Text('上移'),
                    ),
                    PopupMenuItem(
                      value: 'down',
                      enabled: index + 1 < rules.length,
                      child: const Text('下移'),
                    ),
                    const PopupMenuItem(value: 'delete', child: Text('删除')),
                  ],
                ),
                leading: Icon(
                  rule.enabled
                      ? Icons.check_circle_outline
                      : Icons.remove_circle_outline,
                ),
              ),
            ),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: OutlinedButton.icon(
              onPressed: enabled ? () => _edit(controller) : null,
              icon: const Icon(Icons.add),
              label: const Text('新增规则'),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _edit(AppController controller, {int? index}) async {
    final rules = controller.settings.dnsOrDefault.rules;
    final rule = await showAppDialog<DnsRule>(
      context: context,
      builder: (_) => _DnsRuleDialog(rule: index == null ? null : rules[index]),
    );
    if (!mounted || rule == null) return;
    await _changeRules(controller, (rules) {
      if (index == null) {
        rules.add(rule);
      } else {
        rules[index] = rule;
      }
    });
  }

  Future<bool> _changeRules(
    AppController controller,
    void Function(List<DnsRule>) change,
  ) => _apply(controller, (dns) {
    final rules = List.of(dns.rules);
    change(rules);
    return dns..rules = rules;
  });

  Future<void> _test(AppController controller) async {
    if (_testing) return;
    final host = _testHost.text;
    setState(() {
      _testing = true;
      _testResult = null;
    });
    try {
      if (controller.dnsSettingsManaged && !await _applyText(controller)) {
        return;
      }
      final result = await controller.testDns(host);
      if (!mounted) return;
      final applied = controller.settings.dnsOrDefault.rules;
      final rule = result.rule;
      if (result.error == null &&
          rule != null &&
          rule > 0 &&
          rule <= applied.length) {
        _verifiedRules[rule - 1] = jsonEncode(applied[rule - 1].toJson());
      }
      setState(
        () => _testResult = [
          if (result.server case final server?)
            '服务器：${_probeServerLabel(server, rule, applied)}',
          if (rule != null) '命中规则：第 $rule 条',
          if (result.outbound case final outbound?) '出站：$outbound',
          if (result.addresses.isNotEmpty) result.addresses.join('、'),
          if (result.error case final error?)
            _probeMessage(result.stage, error),
        ].join('\n'),
      );
    } on Exception catch (error) {
      if (mounted) setState(() => _testResult = _message(error));
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Widget _settingField(
    AppController controller,
    TextEditingController field,
    String label, {
    String? hint,
    bool commitOnBlur = true,
  }) {
    final input = _field(
      field,
      label,
      hint: hint,
      enabled: controller.dnsSettingsManaged && !_testing,
      onSubmitted: () => _applyText(controller),
      onTapOutside: (_) => FocusManager.instance.primaryFocus?.unfocus(),
    );
    if (!commitOnBlur) return input;
    return Focus(
      canRequestFocus: false,
      onFocusChange: (focused) {
        if (!focused && mounted && !_testing) _applyText(controller);
      },
      child: input,
    );
  }

  Future<bool> _applyText(AppController controller) {
    final values = (
      direct: _direct.text.trim(),
      proxy: _proxy.text.trim(),
      timeout: _timeout.text.trim(),
      directIp: _directIp.text.trim(),
      proxyIp: _proxyIp.text.trim(),
      bootstrap: _bootstrap.text.trim(),
      bootstrapIp: _bootstrapIp.text.trim(),
      nodeBootstrap: _nodeBootstrap.text.trim(),
      nodeBootstrapIp: _nodeBootstrapIp.text.trim(),
      bootstrapBackup: _bootstrapBackup.text.trim(),
      nodeBootstrapBackup: _nodeBootstrapBackup.text.trim(),
      directBackup: _directBackup.text.trim(),
      proxyBackup: _proxyBackup.text.trim(),
    );
    return _apply(
      controller,
      (dns) => dns
        ..directServer = values.direct
        ..proxyServer = values.proxy
        ..timeout = values.timeout
        ..directAddress = values.directIp
        ..proxyAddress = values.proxyIp
        ..bootstrapServerOverride = values.bootstrap
        ..bootstrapAddress = values.bootstrapIp
        ..nodeBootstrapServer = values.nodeBootstrap
        ..nodeBootstrapAddress = values.nodeBootstrapIp
        ..bootstrapBackup = values.bootstrapBackup
        ..nodeBootstrapBackup = values.nodeBootstrapBackup
        ..directBackup = values.directBackup
        ..proxyBackup = values.proxyBackup,
    );
  }

  Future<bool> _apply(
    AppController controller,
    DnsSettings Function(DnsSettings) change,
  ) async {
    final previous = _editTask;
    final task = () async {
      if (previous != null) await previous;
      try {
        final current = controller.settings.dnsOrDefault;
        await controller.updateDns(change);
        if (mounted && !identical(current, controller.settings.dnsOrDefault)) {
          setState(() {
            _verifiedRules.clear();
            _testResult = null;
          });
        }
        return true;
      } catch (error) {
        if (mounted) {
          _showError(
            context,
            error is Exception ? _message(error) : error.toString(),
          );
        }
        return false;
      }
    }();
    _editTask = task;
    try {
      return await task;
    } finally {
      if (identical(_editTask, task)) _editTask = null;
    }
  }

  void _showError(BuildContext context, String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }
}

String _message(Exception error) =>
    error is FormatException ? error.message.toString() : error.toString();

String _probeMessage(String? stage, String error) => switch (stage) {
  'bootstrap' => '引导解析失败\n$error',
  'route' => '上游连接被流量规则阻断\n$error',
  'connection' => '当前出站连接失败\n$error',
  _ => error,
};

String _probeServerLabel(String tag, int? rule, List<DnsRule> applied) {
  const suffix = '-fallback';
  final backup = tag.endsWith(suffix);
  final server = backup ? tag.substring(0, tag.length - suffix.length) : tag;
  final label = switch (server) {
    'dns-direct' => '直连 DNS',
    'dns-proxy' => '代理 DNS',
    _
        when rule != null &&
            rule > 0 &&
            rule <= applied.length &&
            applied[rule - 1].target == DnsTarget.custom =>
      applied[rule - 1].server,
    _ => server,
  };
  return backup ? '$label 的备用服务器' : label;
}

Widget _field(
  TextEditingController controller,
  String label, {
  String? hint,
  bool enabled = true,
  VoidCallback? onSubmitted,
  TapRegionCallback? onTapOutside,
}) => Padding(
  padding: const EdgeInsets.only(bottom: 12),
  child: TextField(
    controller: controller,
    decoration: InputDecoration(labelText: label, hintText: hint),
    enabled: enabled,
    onSubmitted: onSubmitted == null ? null : (_) => onSubmitted(),
    onTapOutside: onTapOutside,
  ),
);

String _matchLabel(DnsMatch match) => switch (match) {
  DnsMatch.domain => '域名',
  DnsMatch.domainSuffix => '域名后缀',
  DnsMatch.domainKeyword => '域名关键词',
  DnsMatch.domainRegex => '域名正则',
};

String _targetLabel(DnsTarget target) => switch (target) {
  DnsTarget.direct => '直连 DNS',
  DnsTarget.proxy => '代理 DNS',
  DnsTarget.custom => '自定义 DNS',
};

class _DnsRuleDialog extends StatefulWidget {
  const _DnsRuleDialog({this.rule});
  final DnsRule? rule;

  @override
  State<_DnsRuleDialog> createState() => _DnsRuleDialogState();
}

class _DnsRuleDialogState extends State<_DnsRuleDialog> {
  late DnsMatch _match = widget.rule?.match ?? DnsMatch.domainSuffix;
  late DnsTarget _target = widget.rule?.target ?? DnsTarget.direct;
  late final _value = TextEditingController(text: widget.rule?.value);
  late final _server = TextEditingController(text: widget.rule?.server);
  late final _address = TextEditingController(text: widget.rule?.address);
  late final _backup = TextEditingController(text: widget.rule?.backup);
  String? _error;

  @override
  void dispose() {
    _value.dispose();
    _server.dispose();
    _address.dispose();
    _backup.dispose();
    super.dispose();
  }

  void _submit() {
    final rule = DnsRule(
      match: _match,
      value: _value.text,
      target: _target,
      server: _target == DnsTarget.custom ? _server.text.trim() : '',
      address: _target == DnsTarget.custom ? _address.text.trim() : '',
      backup: _target == DnsTarget.custom ? _backup.text.trim() : '',
      enabled: widget.rule?.enabled ?? true,
    );
    try {
      validateDnsEdit(DnsSettings(rules: [rule]), DnsSettings());
      Navigator.pop(context, rule);
    } on FormatException catch (error) {
      setState(() => _error = error.message.toString());
    }
  }

  @override
  Widget build(BuildContext context) => AppDialog(
    title: Text(widget.rule == null ? '新增 DNS 规则' : '编辑 DNS 规则'),
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DropdownButtonFormField<DnsMatch>(
          initialValue: _match,
          decoration: const InputDecoration(labelText: '匹配方式'),
          items: [
            for (final match in DnsMatch.values)
              DropdownMenuItem(value: match, child: Text(_matchLabel(match))),
          ],
          onChanged: (match) => setState(() => _match = match ?? _match),
        ),
        const SizedBox(height: 12),
        _field(_value, '匹配值'),
        DropdownButtonFormField<DnsTarget>(
          initialValue: _target,
          decoration: const InputDecoration(labelText: '解析服务器'),
          items: [
            for (final target in DnsTarget.values)
              DropdownMenuItem(
                value: target,
                child: Text(_targetLabel(target)),
              ),
          ],
          onChanged: (target) => setState(() => _target = target ?? _target),
        ),
        if (_target == DnsTarget.custom) ...[
          const SizedBox(height: 12),
          _field(_server, '自定义 DNS 地址', hint: 'IP、主机名或加密 DNS URL'),
          _field(_address, '连接 IP', hint: '选填，仍使用原域名验证证书'),
          _field(_backup, '备用 DNS 地址'),
        ],
        if (_error case final error?)
          Text(
            error,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _submit, child: const Text('保存规则')),
    ],
  );
}
