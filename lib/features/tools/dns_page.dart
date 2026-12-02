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
  DnsUpstreamRouting _upstream = DnsUpstreamRouting.legacy;
  List<DnsRule> _rules = [];
  final _verifiedRules = <int, String>{};
  String? _testResult;
  bool _testing = false;
  String? _strategy;
  bool _routing = true;
  bool _sniff = true;
  bool _reverseMapping = true;
  bool _initialized = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialized) return;
    _initialized = true;
    final settings = AppScope.read(context).settings;
    _direct = TextEditingController();
    _proxy = TextEditingController();
    _timeout = TextEditingController();
    _load(settings.pendingDns ?? settings.dnsOrDefault);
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
    _upstream = settings.upstreamRouting;
    _rules = List.of(settings.rules);
    _verifiedRules.clear();
    _testResult = null;
    _strategy = settings.strategy;
    _routing = settings.dnsRouting;
    _sniff = settings.sniff;
    _reverseMapping = settings.reverseMapping;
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
                if (controller.settings.pendingDns != null)
                  const Padding(
                    padding: EdgeInsets.only(bottom: 16),
                    child: Text('有待验证的 DNS 设置，下次连接时试用。'),
                  ),
                SectionCard(
                  title: '解析服务器',
                  icon: Icons.travel_explore_rounded,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextField(
                        controller: _direct,
                        decoration: const InputDecoration(labelText: '直连 DNS'),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _proxy,
                        decoration: const InputDecoration(labelText: '代理 DNS'),
                      ),
                      const SizedBox(height: 12),
                      DropdownButtonFormField<String>(
                        borderRadius: appMenuRadius,
                        dropdownColor: Theme.of(context).popupMenuTheme.color,
                        initialValue: _strategy,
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
                        onChanged: (value) => setState(() => _strategy = value),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _timeout,
                        decoration: const InputDecoration(labelText: '单次查询超时'),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                SectionCard(
                  title: '引导解析',
                  icon: Icons.dns_outlined,
                  child: ExpansionTile(
                    title: const Text('DNS 与节点域名解析'),
                    childrenPadding: const EdgeInsets.only(bottom: 8),
                    children: [
                      _field(_bootstrap, 'DNS 服务器域名解析', hint: '留空时自动发现'),
                      _field(
                        _bootstrapIp,
                        '引导 DNS 的连接 IP',
                        hint: '引导 DNS 使用域名时必填',
                      ),
                      _field(_nodeBootstrap, '代理节点域名解析', hint: '留空时复用 DNS 引导'),
                      _field(_nodeBootstrapIp, '节点解析服务器的连接 IP'),
                      _field(_directIp, '直连 DNS 的连接 IP', hint: '选填，仍使用原域名验证证书'),
                      _field(_proxyIp, '代理 DNS 的连接 IP', hint: '选填，仍使用原域名验证证书'),
                      _field(
                        _bootstrapBackup,
                        '备用 DNS 引导',
                        hint: '选填，须使用 IP 地址',
                      ),
                      _field(
                        _nodeBootstrapBackup,
                        '备用节点引导',
                        hint: '选填，须使用 IP 地址',
                      ),
                      _field(_directBackup, '备用直连 DNS'),
                      _field(_proxyBackup, '备用代理 DNS'),
                    ],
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
                        value: _routing,
                        onChanged: (value) => setState(() => _routing = value),
                      ),
                      SwitchRow(
                        title: 'DNS 遵循路由',
                        value: _upstream == DnsUpstreamRouting.followRules,
                        onChanged: (value) => setState(() {
                          _upstream = value
                              ? DnsUpstreamRouting.followRules
                              : DnsUpstreamRouting.direct;
                        }),
                      ),
                      if (_upstream == DnsUpstreamRouting.legacy) ...[
                        const Text('沿用原设置，直连 DNS 和代理 DNS 使用原有出站。'),
                        TextButton(
                          onPressed: () => setState(
                            () => _upstream = DnsUpstreamRouting.direct,
                          ),
                          child: const Text('统一直连'),
                        ),
                      ] else ...[
                        Text(
                          _upstream == DnsUpstreamRouting.followRules
                              ? '按流量规则连接已选 DNS 服务器。'
                              : '直接连接已选 DNS 服务器。',
                        ),
                        TextButton(
                          onPressed: () => setState(
                            () => _upstream = DnsUpstreamRouting.legacy,
                          ),
                          child: const Text('沿用原设置'),
                        ),
                      ],
                      SwitchRow(
                        title: '协议嗅探',
                        value: _sniff,
                        onChanged: (value) => setState(() => _sniff = value),
                      ),
                      SwitchRow(
                        title: 'DNS 反向映射',
                        value: _reverseMapping,
                        onChanged: (value) =>
                            setState(() => _reverseMapping = value),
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
                      _field(_testHost, '测试域名', hint: '使用当前运行的 DNS 规则'),
                      Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: OutlinedButton(
                          onPressed:
                              controller.running &&
                                  !controller.busy &&
                                  !_testing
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
                const SizedBox(height: 20),
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      if (controller.settings.pendingDns != null)
                        OutlinedButton(
                          onPressed: controller.busy
                              ? null
                              : () => _restore(controller, discard: true),
                          child: const Text('撤销待验证设置'),
                        ),
                      if (controller.settings.previousDns != null)
                        OutlinedButton(
                          onPressed: controller.busy
                              ? null
                              : () => _restore(controller),
                          child: const Text('恢复上次可用设置'),
                        ),
                      FilledButton.icon(
                        onPressed:
                            controller.busy || !controller.dnsSettingsManaged
                            ? null
                            : () => _save(controller),
                        icon: const Icon(Icons.save_outlined),
                        label: const Text('保存并应用'),
                      ),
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
    final enabled = controller.dnsSettingsManaged && !controller.busy;
    return SectionCard(
      title: '域名分流规则',
      icon: Icons.rule_rounded,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            _routing && controller.settings.splitMode == SplitMode.rule
                ? '按顺序匹配，首条命中后选用该 DNS。可用测试域名验证规则。'
                : '规则模式下开启 DNS 分流时生效。',
          ),
          for (final (index, rule) in _rules.indexed)
            ListTile(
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
              onTap: enabled ? () => _edit(index: index) : null,
              trailing: PopupMenuButton<String>(
                enabled: enabled,
                tooltip: '域名规则操作',
                onSelected: (action) {
                  switch (action) {
                    case 'edit':
                      _edit(index: index);
                    case 'toggle':
                      setState(
                        () => _rules[index] = DnsRule(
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
                      setState(
                        () => _rules.insert(index - 1, _rules.removeAt(index)),
                      );
                    case 'down':
                      setState(
                        () => _rules.insert(index + 1, _rules.removeAt(index)),
                      );
                    case 'delete':
                      setState(() => _rules.removeAt(index));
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
                    enabled: index + 1 < _rules.length,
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
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: OutlinedButton.icon(
              onPressed: enabled ? () => _edit() : null,
              icon: const Icon(Icons.add),
              label: const Text('新增规则'),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _edit({int? index}) async {
    final rule = await showAppDialog<DnsRule>(
      context: context,
      builder: (_) =>
          _DnsRuleDialog(rule: index == null ? null : _rules[index]),
    );
    if (!mounted || rule == null) return;
    setState(() {
      if (index == null) {
        _rules.add(rule);
      } else {
        _rules[index] = rule;
      }
    });
  }

  Future<void> _restore(
    AppController controller, {
    bool discard = false,
  }) async {
    try {
      if (discard) {
        await controller.discardPendingDns();
      } else {
        await controller.restoreDns();
      }
      if (!mounted) return;
      setState(() => _load(controller.settings.dnsOrDefault));
      _showError(context, '已恢复 DNS 设置');
    } on Exception catch (error) {
      if (mounted) _showError(context, _message(error));
    }
  }

  Future<void> _test(AppController controller) async {
    setState(() {
      _testing = true;
      _testResult = null;
    });
    try {
      final result = await controller.testDns(_testHost.text);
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

  Future<void> _save(AppController controller) async {
    final direct = _direct.text.trim();
    final proxy = _proxy.text.trim();
    if (direct.toLowerCase().contains('fakeip') ||
        proxy.toLowerCase().contains('fakeip')) {
      _showError(context, 'DNS 地址不能使用 FakeIP');
      return;
    }
    if (direct.isEmpty || proxy.isEmpty) {
      _showError(context, 'DNS 地址不能为空');
      return;
    }
    if (_strategy == null) {
      _showError(context, '请选择解析策略');
      return;
    }
    try {
      await controller.updateDns(
        (dns) => dns
          ..directServer = direct
          ..proxyServer = proxy
          ..strategy = _strategy!
          ..timeout = _timeout.text.trim()
          ..dnsRouting = _routing
          ..sniff = _sniff
          ..reverseMapping = _reverseMapping
          ..upstreamRouting = _upstream
          ..directAddress = _directIp.text.trim()
          ..proxyAddress = _proxyIp.text.trim()
          ..bootstrapServerOverride = _bootstrap.text.trim()
          ..bootstrapAddress = _bootstrapIp.text.trim()
          ..nodeBootstrapServer = _nodeBootstrap.text.trim()
          ..nodeBootstrapAddress = _nodeBootstrapIp.text.trim()
          ..bootstrapBackup = _bootstrapBackup.text.trim()
          ..nodeBootstrapBackup = _nodeBootstrapBackup.text.trim()
          ..directBackup = _directBackup.text.trim()
          ..proxyBackup = _proxyBackup.text.trim()
          ..rules = List.of(_rules),
      );
      if (!mounted) return;
      setState(() {
        _verifiedRules.clear();
        _testResult = null;
      });
      _showError(
        context,
        controller.settings.pendingDns != null
            ? 'DNS 草稿已保存，下次连接时验证'
            : 'DNS 设置已验证并应用',
      );
    } on Exception catch (error) {
      if (mounted) _showError(context, _message(error));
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

Widget _field(TextEditingController controller, String label, {String? hint}) =>
    Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: TextField(
        controller: controller,
        decoration: InputDecoration(labelText: label, hintText: hint),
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
