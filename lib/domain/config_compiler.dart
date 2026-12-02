import 'dart:convert';
import 'dart:io';

import 'cidr_routes.dart';
import 'config_policy.dart';
import 'dns_configuration.dart';
import 'models.dart';

class ConfigCompileException implements Exception {
  const ConfigCompileException(this.message, {this.violations = const []});

  final String message;
  final List<PolicyViolation> violations;

  @override
  String toString() => message;
}

enum CompileTarget { windows, android, linux }

bool _hasTunInbound(Object? inbounds) =>
    inbounds is List &&
    inbounds.any((item) => item is Map && item['type'] == 'tun');

class CompiledConfig {
  const CompiledConfig({
    required this.json,
    required this.encoded,
    required this.warnings,
    required this.nodeTags,
    required this.proxyGroupTag,
    required this.custom,
    this.routeRuleNames = const {},
    this.hasGeneratedProxyOutbounds = false,
    this._hasAutoCandidates = false,
  });

  final Map<String, dynamic> json;
  final String encoded;
  final List<String> warnings;
  final Map<String, String> nodeTags;
  final String proxyGroupTag;
  final bool custom;
  final Map<int, String> routeRuleNames;
  final bool hasGeneratedProxyOutbounds;
  final bool _hasAutoCandidates;

  String? get generatedManualDefault {
    if (!hasGeneratedProxyOutbounds) return null;
    for (final outbound in json['outbounds'] as List) {
      if (outbound case {
        'tag': ConfigCompiler.proxyTag,
        'default': String tag,
      }) {
        return tag;
      }
    }
    return null;
  }

  bool hasSameSubscriptionConfig(CompiledConfig other) {
    if (!_sameJson(_subscriptionOutbounds, other._subscriptionOutbounds)) {
      return false;
    }
    if (_hasAutoCandidates == other._hasAutoCandidates &&
        proxyGroupTag == other.proxyGroupTag) {
      return true;
    }
    // An advanced override can keep the outbounds fixed while generated DNS
    // and route rules still switch between the manual and automatic groups.
    return _sameJson(json['dns'], other.json['dns']) &&
        _sameRouteField(other, 'final') &&
        _sameRouteField(other, 'rules');
  }

  bool _sameRouteField(CompiledConfig other, String key) {
    final route = json['route'];
    final otherRoute = other.json['route'];
    return _sameJson(
      route is Map ? route[key] : null,
      otherRoute is Map ? otherRoute[key] : null,
    );
  }

  Object? get _subscriptionOutbounds {
    final outbounds = json['outbounds'];
    if (!hasGeneratedProxyOutbounds || outbounds is! List) return outbounds;
    // Choosing a node can hot-switch the selector after startup. Its saved
    // default and the URL test's initial preference can then differ from the
    // loaded config. Compare members and keep the original subscription order
    // in the selector, where it also determines the fallback.
    return [
      for (final outbound in outbounds.cast<Map<String, dynamic>>())
        switch (outbound['tag']) {
          ConfigCompiler.proxyTag => {...outbound}..remove('default'),
          ConfigCompiler.autoTag => {
            ...outbound,
            'outbounds': (outbound['outbounds'] as List).toSet(),
          },
          _ => outbound,
        },
    ];
  }

  static bool _sameJson(Object? first, Object? second) {
    if (identical(first, second)) return true;
    return switch ((first, second)) {
      (final Map a, final Map b) =>
        a.length == b.length &&
            a.keys.every(
              (key) => b.containsKey(key) && _sameJson(a[key], b[key]),
            ),
      (final List a, final List b) =>
        a.length == b.length &&
            Iterable<int>.generate(a.length)
                .every((i) => _sameJson(a[i], b[i])),
      (final Set a, final Set b) => a.length == b.length && a.containsAll(b),
      _ => first == second,
    };
  }

  Iterable<String> get localRuleSetPaths sync* {
    final route = json['route'];
    if (route is! Map) return;
    final ruleSets = route['rule_set'];
    if (ruleSets is! List) return;
    for (final entry in ruleSets) {
      if (entry is! Map || entry['type'] != 'local') continue;
      final path = entry['path'];
      if (path is String) yield path;
    }
  }

  bool get hasTunInbound => _hasTunInbound(json['inbounds']);

  static const _hidden = '<已隐藏>';
  static const _credentialFields = {
    'auth',
    'auth_str',
    'password',
    'username',
    'uuid',
    'secret',
    'token',
    'private_key',
    'pre_shared_key',
    'api_key',
    'authorization',
    'proxy-authorization',
    'cookie',
    'x-api-key',
  };
  static final _credentialSuffix = RegExp(
    r'_(password|username|passphrase|token|secret|private_key|api_key)$',
  );

  Map<String, dynamic> get redactedJson => _redactFields(json);

  static bool containsRedactedValue(Object? value) => switch (value) {
    Map() => value.values.any(containsRedactedValue),
    List() => value.any(containsRedactedValue),
    _ => value == _hidden,
  };

  static Map<String, dynamic> _redactFields(Map fields) => {
    for (final entry in fields.entries)
      if (entry.key case final String key) key: _redactField(key, entry.value),
  };

  static Object? _redactField(String key, Object? value) {
    final name = key.toLowerCase();
    if (_credentialFields.contains(name) || _credentialSuffix.hasMatch(name)) {
      return _hidden;
    }
    if ((name == 'headers' || name.endsWith('_headers')) && value is Map) {
      return {for (final key in value.keys) key: _hidden};
    }
    return _redact(value);
  }

  static Object? _redact(Object? value) {
    if (value is List) return value.map(_redact).toList();
    if (value is Map) return _redactFields(value);
    if (value is String && value.contains('://')) {
      final uri = Uri.tryParse(value);
      if (uri != null &&
          uri.hasAuthority &&
          (uri.userInfo.isNotEmpty ||
              (uri.path.isNotEmpty && uri.path != '/') ||
              uri.hasQuery ||
              uri.hasFragment)) {
        return _hidden;
      }
    }
    return value;
  }
}

class RoutingPreview {
  const RoutingPreview({
    required this.coreRules,
    required this.activeRuleIds,
    required this.finalOutbound,
    required this.overridden,
  });

  final List<Map<String, dynamic>> coreRules;
  final Set<String> activeRuleIds;
  final String? finalOutbound;
  final bool overridden;
}

class ConfigCompiler {
  ConfigCompiler._();

  static const proxyTag = 'proxy';
  static const autoTag = 'auto';
  static const directTag = 'direct';
  static const mixedTag = 'mixed-in';
  static const tunTag = 'tun-in';
  static const bootstrapTag = 'dns-bootstrap';
  static const systemTag = 'dns-system';
  static const wireGuardTag = 'neko-wireguard';
  static const physicalTag = 'neko-physical';
  static const wireGuardBootstrapTag = 'neko-wireguard-bootstrap';

  static String nodeTag(ProxyNode node) => 'node-${node.id}';

  static Iterable<ProxyNode> ruleTargetNodes(AppSnapshot snapshot) =>
      _ruleTargetNodes(snapshot, _generatedNodes(snapshot));

  static Iterable<ProxyNode> _generatedNodes(AppSnapshot snapshot) sync* {
    if (snapshot.outboundMode == OutboundMode.wireGuard) return;
    final seenIds = <String>{};
    for (final node in snapshot.allNodes) {
      if (_isSupportedOutbound(node.outbound) && seenIds.add(node.id)) {
        yield node;
      }
    }
  }

  static Iterable<ProxyNode> _ruleTargetNodes(
    AppSnapshot snapshot,
    Iterable<ProxyNode> nodes,
  ) =>
      snapshot.useCustomConfig || snapshot.advancedJson.containsKey('outbounds')
      ? const []
      : nodes;

  static Map<String, dynamic> subscriptionOutbound(ProxyNode node) =>
      Map<String, dynamic>.of(node.outbound)
        ..remove('tag')
        ..remove('detour')
        ..remove('domain_resolver');

  static Iterable<ProxyNode> autoCandidates(
    Iterable<ProxyNode> nodes,
    Iterable<Subscription> subscriptions,
  ) {
    final disabledGroupIds = {
      for (final group in subscriptions)
        if (!group.autoEnabled) group.id,
    };
    return nodes.where(
      (node) =>
          node.autoEnabled && !disabledGroupIds.contains(node.subscriptionId),
    );
  }

  static String ruleSetDirectory(String cachePath) {
    final forward = cachePath.lastIndexOf('/');
    final backward = cachePath.lastIndexOf('\\');
    final index = forward > backward ? forward : backward;
    if (index < 0) return 'rules';
    final separator = index == forward ? '/' : '\\';
    return '${cachePath.substring(0, index)}${separator}rules';
  }

  static String _ruleSetPath(String directory, String name) {
    final forward = directory.lastIndexOf('/');
    final backward = directory.lastIndexOf('\\');
    final separator = forward > backward ? '/' : '\\';
    return '$directory$separator$name';
  }

  static CompiledConfig compile(
    AppSnapshot snapshot, {
    required CompileTarget target,
    required String cachePath,
    Map<String, String>? ruleSetPaths,
    String? logPath,
    bool testOnly = false,
    List<String> systemDnsServers = const [],
    bool legacyUsesSystemDns = true,
  }) {
    if (snapshot.useCustomConfig) {
      if (testOnly) {
        throw const ConfigCompileException('完整自定义配置无法映射节点标签，未连接时不能测速，请先连接。');
      }
      return _compileCustom(snapshot, target);
    }

    final wireGuardOnly = snapshot.outboundMode == OutboundMode.wireGuard;
    final WireGuardConfig? wireGuard;
    if (snapshot.outboundMode == OutboundMode.proxy) {
      wireGuard = null;
    } else {
      final profile = snapshot.wireGuardProfile;
      if (profile == null) {
        throw const ConfigCompileException('请选择 WireGuard 配置。');
      }
      try {
        wireGuard = profile.parse();
      } on FormatException catch (error) {
        throw ConfigCompileException(error.message);
      }
      if (snapshot.advancedJson.keys.any(
        const {
          'inbounds',
          'outbounds',
          'endpoints',
          'dns',
          'route',
          'services',
          'http_clients',
        }.contains,
      )) {
        throw const ConfigCompileException(
          '高级 JSON 与 WireGuard 的入站、出站或 DNS 配置冲突。',
        );
      }
    }

    final nodes = _generatedNodes(snapshot).toList();
    if (nodes.isEmpty && !wireGuardOnly) {
      throw const ConfigCompileException('没有可用的节点，请先导入订阅或节点。');
    }

    final warnings = <String>[];
    final settings = snapshot.settings;
    final useTun = target == CompileTarget.android
        ? settings.vpnEnabled
        : settings.tunEnabled;
    final selectionAuto = settings.selectionMode == SelectionMode.auto;
    final autoNodes = autoCandidates(nodes, snapshot.subscriptions).toList();
    final useAuto = selectionAuto && autoNodes.isNotEmpty;
    if (selectionAuto && autoNodes.isEmpty) {
      warnings.add('自动选择没有候选节点，已暂时使用手动选择。');
    }
    final proxyGroupTag = useAuto ? autoTag : proxyTag;

    // IDs are already unique, and nodeTag maps each ID to a unique tag.
    final nodeTags = {for (final node in nodes) node.id: nodeTag(node)};

    final manualNode = snapshot.nodeById(settings.manualNodeId);
    final selectedTag =
        manualNode != null && nodeTags.containsKey(manualNode.id)
        ? nodeTags[manualNode.id]
        : nodes.isEmpty
        ? null
        : nodeTags[nodes.first.id];

    final outbounds = <Map<String, dynamic>>[
      {
        'type': 'direct',
        'tag': directTag,
        // A completely empty direct outbound is rejected when used as a DNS
        // detour, so keep a harmless explicit dialer option.
        'connect_timeout': '10s',
      },
    ];

    if (!wireGuardOnly) {
      outbounds.add({
        'type': 'selector',
        'tag': proxyTag,
        'outbounds': [for (final node in nodes) nodeTags[node.id]!],
        'default': selectedTag,
      });
    }

    if (!testOnly && autoNodes.isNotEmpty) {
      // Until the first urltest finishes, sing-box selects the group's first
      // outbound. Start from the node the user chose last instead of whatever
      // happens to come first in the subscription.
      final autoCandidates = [...autoNodes];
      final manualIndex = manualNode == null
          ? -1
          : autoCandidates.indexWhere((node) => node.id == manualNode.id);
      if (manualIndex > 0) {
        autoCandidates.insert(0, autoCandidates.removeAt(manualIndex));
      }
      outbounds.add({
        'type': 'urltest',
        'tag': autoTag,
        'outbounds': [for (final node in autoCandidates) nodeTags[node.id]!],
        'url': settings.advancedOrDefault.urlTestUrl,
        'interval': settings.advancedOrDefault.urlTestInterval,
        'tolerance': settings.advancedOrDefault.urlTestTolerance,
        'idle_timeout': settings.advancedOrDefault.urlTestIdleTimeout,
        'interrupt_exist_connections':
            settings.advancedOrDefault.interruptExistingConnections,
      });
    }

    for (final node in nodes) {
      final outbound = subscriptionOutbound(node);
      if (node.outbound['detour'] != null) {
        warnings.add('节点「${node.name}」的 detour 引用未包含在订阅中，已忽略。');
      }
      if (node.outbound['domain_resolver'] != null) {
        warnings.add('节点「${node.name}」的 domain_resolver 引用未包含在订阅中，已忽略。');
      }
      outbound['tag'] = nodeTags[node.id]!;
      outbounds.add(outbound);
    }

    final systemDns = _systemDnsAddress(systemDnsServers);
    final legacySystemDns = legacyUsesSystemDns ? systemDns : null;
    final availableRuleSets =
        ruleSetPaths ??
        {
          for (final tag in builtInRuleSetTags)
            tag: _ruleSetPath(ruleSetDirectory(cachePath), '$tag.srs'),
        };
    final activeRuleSets = !testOnly && settings.splitMode == SplitMode.rule
        ? snapshot.activeRuleSetTags(availableRuleSets.containsKey)
        : const <String>{};
    final dns = testOnly
        ? _buildTestDns(snapshot, warnings, legacySystemDns)
        : _buildDns(
            snapshot,
            target,
            useTun,
            proxyGroupTag,
            warnings,
            legacySystemDns,
            activeRuleSets,
          );
    final editableRules = <int, RoutingRule>{};
    final route = testOnly
        ? <String, dynamic>{
            'final': proxyTag,
            'default_domain_resolver': {
              'server': legacySystemDns == null ? 'dns-direct' : systemTag,
            },
          }
        : _buildRoute(
            snapshot,
            useTun,
            proxyGroupTag,
            {
              for (final node in _ruleTargetNodes(snapshot, nodes))
                node.id: nodeTag(node),
            },
            warnings,
            availableRuleSets,
            activeRuleSets,
            legacySystemDns,
            editableRules,
          );
    final inbounds = <Map<String, dynamic>>[
      if (!testOnly) _buildMixedInbound(snapshot, target),
      if (!testOnly && useTun) _buildTunInbound(snapshot, target, warnings),
    ];
    final effectiveInbounds =
        !testOnly && snapshot.advancedJson.containsKey('inbounds')
        ? snapshot.advancedJson['inbounds']
        : inbounds;
    // VpnService protects Android sockets when a TUN is active. Without a
    // TUN, Android already routes sockets through the system default network.
    route['auto_detect_interface'] =
        (target == CompileTarget.windows && wireGuard != null) ||
        _hasTunInbound(effectiveInbounds);

    final config = <String, dynamic>{
      'log': testOnly
          ? {'level': 'warn'}
          : {
              'level': settings.advancedOrDefault.logLevel,
              'timestamp': true,
              if (logPath != null && logPath.isNotEmpty) 'output': logPath,
            },
      'dns': dns,
      'inbounds': inbounds,
      'outbounds': outbounds,
      'route': route,
      if (!testOnly)
        'experimental': {
          'cache_file': {'enabled': true, 'path': cachePath},
        },
    };

    if (wireGuard != null) {
      _applyWireGuard(
        wireGuard,
        config,
        dns,
        route,
        outbounds,
        inbounds,
        nodeTags,
        only: wireGuardOnly,
        target: target,
        tunIpv6Enabled: settings.tunOrDefault.ipv6,
        systemDns: systemDns,
      );
      if (wireGuardOnly) editableRules.clear();
    }
    if (!wireGuardOnly) {
      try {
        _applyDnsSettings(
          snapshot,
          dns,
          route,
          outbounds,
          nodeTags,
          proxyGroupTag,
          systemDns,
          wireGuard,
          testOnly: testOnly,
          allowTunnelIpv6:
              target != CompileTarget.android ||
              !useTun ||
              settings.tunOrDefault.ipv6,
        );
      } on FormatException catch (error) {
        throw ConfigCompileException(error.message);
      }
    }
    final generatedRules = route['rules'];

    if (!testOnly && snapshot.advancedJson.isNotEmpty) {
      _deepMerge(config, snapshot.advancedJson, warnings);
    }
    _protectDnsDialers(config, outbounds, dns);

    _validateDesktopProxy(config, target);
    final violations = ConfigPolicy.validate(config);
    if (violations.isNotEmpty) {
      throw ConfigCompileException(
        '配置包含不支持的设置：${violations.map((e) => e.message).toSet().join('；')}',
        violations: violations,
      );
    }

    final effectiveRoute = config['route'];
    return CompiledConfig(
      json: config,
      encoded: const JsonEncoder.withIndent('  ').convert(config),
      warnings: warnings,
      nodeTags: nodeTags,
      proxyGroupTag: proxyGroupTag,
      custom: false,
      hasGeneratedProxyOutbounds:
          !wireGuardOnly && identical(config['outbounds'], outbounds),
      hasAutoCandidates: autoNodes.isNotEmpty,
      // Advanced JSON can replace the entire rule list, invalidating its indices.
      routeRuleNames:
          effectiveRoute is Map &&
              identical(generatedRules, effectiveRoute['rules'])
          ? Map.unmodifiable({
              for (final entry in editableRules.entries)
                entry.key: entry.value.name,
            })
          : const {},
    );
  }

  /// Builds the route list without needing a connected core or any nodes.
  static RoutingPreview previewRouting(
    AppSnapshot snapshot, {
    required CompileTarget target,
    Map<String, String>? ruleSetPaths,
  }) {
    final editable = <int, RoutingRule>{};
    final Map<String, dynamic> config;
    var overridden = snapshot.useCustomConfig;
    if (snapshot.useCustomConfig) {
      config = _compileCustom(snapshot, target).redactedJson;
    } else {
      final paths =
          ruleSetPaths ?? {for (final tag in builtInRuleSetTags) tag: tag};
      final nodes = _generatedNodes(snapshot).toList();
      final hasAutoGroup = autoCandidates(
        nodes,
        snapshot.subscriptions,
      ).isNotEmpty;
      final proxyGroup =
          snapshot.settings.selectionMode == SelectionMode.auto && hasAutoGroup
          ? autoTag
          : proxyTag;
      final route = _buildRoute(
        snapshot,
        target == CompileTarget.android
            ? snapshot.settings.vpnEnabled
            : snapshot.settings.tunEnabled,
        proxyGroup,
        {
          for (final node in _ruleTargetNodes(snapshot, nodes))
            node.id: nodeTag(node),
        },
        [],
        paths,
        snapshot.activeRuleSetTags(paths.containsKey),
        null,
        editable,
      );
      final generated = route['rules'];
      config = {'route': route};
      if (snapshot.advancedJson.containsKey('route')) {
        _deepMerge(config, {'route': snapshot.advancedJson['route']}, []);
      }
      final effective = config['route'];
      overridden =
          effective is! Map || !identical(effective['rules'], generated);
      if (overridden) editable.clear();
    }
    final route = config['route'];
    final rules = route is Map ? route['rules'] : null;
    final outbounds = config['outbounds'] ?? snapshot.advancedJson['outbounds'];
    final firstOutbound = outbounds is List && outbounds.firstOrNull is Map
        ? (outbounds.first as Map)['tag']
        : null;
    final fallback = route is Map ? route['final'] : null;
    return RoutingPreview(
      coreRules: [
        if (rules is List)
          for (final (index, rule) in rules.indexed)
            if (rule is Map && !editable.containsKey(index))
              Map<String, dynamic>.from(rule),
      ],
      activeRuleIds: {for (final rule in editable.values) rule.id},
      finalOutbound: fallback is String && fallback.isNotEmpty
          ? fallback
          : firstOutbound is String && firstOutbound.isNotEmpty
          ? firstOutbound
          : snapshot.useCustomConfig
          ? null
          : directTag,
      overridden: overridden,
    );
  }

  static void _applyWireGuard(
    WireGuardConfig profile,
    Map<String, dynamic> config,
    Map<String, dynamic> dns,
    Map<String, dynamic> route,
    List<Map<String, dynamic>> outbounds,
    List<Map<String, dynamic>> inbounds,
    Map<String, String> nodeTags, {
    required bool only,
    required CompileTarget target,
    required bool tunIpv6Enabled,
    required String? systemDns,
  }) {
    final windowsStandalone = only && target == CompileTarget.windows;
    final forwardTunPackets = windowsStandalone && _hasTunInbound(inbounds);
    final restrictUncovered = windowsStandalone && profile.windowsProtection;
    final allowedIps = profile.allowedIps;
    final interfaceAddresses = profile.options['address'] as List<String>;
    final hasIpv4Tunnel =
        interfaceAddresses.any((address) => !address.contains(':')) &&
        allowedIps.any((prefix) => !prefix.contains(':'));
    final hasIpv6Tunnel =
        interfaceAddresses.any((address) => address.contains(':')) &&
        allowedIps.any((prefix) => prefix.contains(':'));
    if (only && !hasIpv4Tunnel && !hasIpv6Tunnel) {
      throw const ConfigCompileException(
        'WireGuard 的 Address 和 AllowedIPs 没有可用的同类地址。',
      );
    }
    // Keep IPv6 for an IPv6-only profile. A dual-stack Android VPN can omit
    // IPv6 when the profile's gateway only provides working IPv4 connectivity.
    final useIpv6ForTun =
        hasIpv6Tunnel &&
        (target != CompileTarget.android || !hasIpv4Tunnel || tunIpv6Enabled);
    final useIpv6ForDns = _hasTunInbound(inbounds)
        ? useIpv6ForTun
        : hasIpv6Tunnel;
    final fullTunnel = _isFullWireGuard(profile, useIpv6: useIpv6ForDns);
    final hasDomainPeer = profile.peers.any(
      (peer) => InternetAddress.tryParse(peer['address'] as String) == null,
    );
    final endpoint = profile.toEndpoint(
      wireGuardTag,
      resolver: hasDomainPeer ? wireGuardBootstrapTag : null,
    );
    if (forwardTunPackets) {
      // Use the core's WireGuard default for both ends of the packet path
      // unless the profile supplies its own MTU.
      endpoint.putIfAbsent('mtu', () => 1408);
    }
    config['endpoints'] = [endpoint];
    final physical = outbounds.first;
    physical['tag'] = physicalTag;
    outbounds.insert(1, {
      'type': 'neko-wireguard-route',
      'tag': directTag,
      'endpoint': wireGuardTag,
      'physical': physicalTag,
      'allowed_ips': allowedIps,
      'resolver': 'dns-direct',
      if (fullTunnel && !restrictUncovered) 'block_uncovered': true,
      // Without TUN, restrict proxy dials locally without changing the firewall.
      if (restrictUncovered)
        (forwardTunPackets ? 'protect_windows' : 'block_uncovered'): true,
    });
    for (final outbound in outbounds.skip(2)) {
      if (!nodeTags.containsValue(outbound['tag'])) continue;
      outbound['detour'] = directTag;
      if (outbound['server'] case final String host when _isDomain(host)) {
        outbound['domain_resolver'] = {'server': 'dns-direct'};
      }
    }
    final servers = (dns['servers'] as List).cast<Map<String, dynamic>>();
    servers.removeWhere((server) => server['tag'] == systemTag);
    for (var index = 0; index < servers.length; index++) {
      final server = servers[index];
      if (server['type'] != 'local') continue;
      if (fullTunnel) {
        if (profile.dns.isEmpty) {
          throw const ConfigCompileException(
            'WireGuard 全隧道的系统 DNS 需要在 WireGuard 配置中填写明确 DNS 地址',
          );
        }
        servers[index] = {
          'tag': server['tag'],
          'type': 'neko-wireguard-dns',
          'servers': profile.dns,
          'search_domains': profile.searchDomains,
          'detour': directTag,
        };
        continue;
      }
      server['prefer_go'] = true;
      server['detour'] = server['tag'] == 'dns-proxy'
          ? (route['final'] == autoTag ? autoTag : proxyTag)
          : directTag;
    }
    if (hasDomainPeer) {
      if (fullTunnel && systemDns == null) {
        throw const ConfigCompileException(
          '找不到用于建立 WireGuard 的物理网络 DNS，请为 WireGuard 对端填写 IP 地址',
        );
      }
      servers.add({
        'tag': wireGuardBootstrapTag,
        if (systemDns == null)
          'type': 'local'
        else ...{
          'type': 'udp',
          'server': systemDns,
          'detour': physicalTag,
        },
      });
    }
    if (profile.dns.isNotEmpty || only) {
      servers.removeWhere((server) => server['tag'] == 'dns-direct');
      servers.add(
        profile.dns.isEmpty
            ? {
                'tag': 'dns-direct',
                if (systemDns == null && !fullTunnel) ...{
                  'type': 'local',
                  'prefer_go': true,
                  'detour': directTag,
                } else ...{
                  'type': 'udp',
                  'server': systemDns ?? DnsSettings.bootstrapServer,
                  'detour': directTag,
                },
              }
            : {
                'type': 'neko-wireguard-dns',
                'tag': 'dns-direct',
                'servers': profile.dns,
                if (profile.searchDomains.isNotEmpty)
                  'search_domains': profile.searchDomains,
                'detour': directTag,
              },
      );
    }
    route['default_domain_resolver'] = {'server': 'dns-direct'};
    final tunRoutes = [
      for (final prefix in allowedIps)
        if (prefix.contains(':') ? useIpv6ForTun : hasIpv4Tunnel) prefix,
    ];
    for (final inbound in inbounds.where((item) => item['type'] == 'tun')) {
      if (!only) {
        // OS route exclusions act before sing-box sees the packet. Leave WG
        // networks in TUN so the normal rules and AllowedIPs can route them.
        final lanBypass = inbound['route_exclude_address'] as List<String>?;
        if (lanBypass != null) {
          final remaining = subtractRoutePrefixes(lanBypass, allowedIps);
          if (remaining.isEmpty) {
            inbound.remove('route_exclude_address');
          } else {
            inbound['route_exclude_address'] = remaining;
          }
        }
        continue;
      }
      inbound['auto_route'] = true;
      inbound.remove('route_exclude_address');
      final addresses = inbound['address'] as List<String>;
      inbound['route_address'] = tunRoutes;
      if (forwardTunPackets) inbound['mtu'] = endpoint['mtu'];
      if (!useIpv6ForTun) {
        addresses.removeWhere((address) => address.contains(':'));
      } else if (!addresses.any((address) => address.contains(':'))) {
        addresses.add('fdfe:dcba:9876::1/126');
      }
    }
    if (only) {
      servers.removeWhere(
        (server) => !const {
          'dns-direct',
          wireGuardBootstrapTag,
        }.contains(server['tag']),
      );
      dns.remove('rules');
      dns['final'] = 'dns-direct';
      // DNS must not advertise a family which this tunnel cannot carry.
      dns['strategy'] = !useIpv6ForDns
          ? 'ipv4_only'
          : hasIpv4Tunnel
          ? 'prefer_ipv4'
          : 'ipv6_only';
      route
        ..remove('rule_set')
        ..remove('find_process')
        ..['final'] = directTag
        ..['rules'] = [
          {
            'inbound': [wireGuardTag],
            'action': 'reject',
          },
          {'port': 53, 'action': 'hijack-dns'},
          if (forwardTunPackets)
            {
              // Let sing-box forward the original packets to WireGuard.
              // The loopback proxy and DNS still use the dialer below.
              'inbound': [tunTag],
              'ip_cidr': tunRoutes,
              'action': 'route',
              'outbound': wireGuardTag,
            },
        ];
    }
  }

  static bool _isFullWireGuard(WireGuardConfig profile, {bool useIpv6 = true}) {
    final addresses = (profile.options['address'] as List<String>);
    final families = [
      if (addresses.any((value) => !value.contains(':')) &&
          profile.allowedIps.any((value) => !value.contains(':')))
        '0.0.0.0/0',
      if (useIpv6 &&
          addresses.any((value) => value.contains(':')) &&
          profile.allowedIps.any((value) => value.contains(':')))
        '::/0',
    ];
    return families.isNotEmpty &&
        subtractRoutePrefixes(families, profile.allowedIps).isEmpty;
  }

  static void _applyDnsSettings(
    AppSnapshot snapshot,
    Map<String, dynamic> dns,
    Map<String, dynamic> route,
    List<Map<String, dynamic>> outbounds,
    Map<String, String> nodeTags,
    String proxyGroupTag,
    String? systemDns,
    WireGuardConfig? wireGuard, {
    required bool allowTunnelIpv6,
    required bool testOnly,
  }) {
    final settings = snapshot.settings.dnsOrDefault;
    final activeRules =
        !testOnly &&
            snapshot.settings.splitMode == SplitMode.rule &&
            settings.dnsRouting
        ? settings.rules.indexed.where((entry) => entry.$2.enabled)
        : const <(int, DnsRule)>[];
    final legacy = settings.upstreamRouting == DnsUpstreamRouting.legacy;
    final explicit =
        !legacy ||
        settings.directAddress.isNotEmpty ||
        settings.proxyAddress.isNotEmpty ||
        settings.bootstrapServerOverride.isNotEmpty ||
        settings.nodeBootstrapServer.isNotEmpty ||
        settings.bootstrapBackup.isNotEmpty ||
        settings.nodeBootstrapBackup.isNotEmpty ||
        settings.directBackup.isNotEmpty ||
        settings.proxyBackup.isNotEmpty ||
        settings.useConfiguredDirect;
    final useCustom = activeRules.any(
      (entry) => entry.$2.target == DnsTarget.custom,
    );
    if (!explicit && activeRules.isEmpty) return;

    final servers = (dns['servers'] as List).cast<Map<String, dynamic>>();
    final fullTunnel = outbounds.any(
      (item) => item['tag'] == directTag && item['block_uncovered'] == true,
    );
    var bootstrapStrategy = 'prefer_ipv4';
    if (fullTunnel && wireGuard != null) {
      final addresses = wireGuard.options['address'] as List<String>;
      final ipv4 =
          addresses.any((value) => !value.contains(':')) &&
          wireGuard.allowedIps.any((value) => !value.contains(':'));
      final ipv6 =
          addresses.any((value) => value.contains(':')) &&
          wireGuard.allowedIps.any((value) => value.contains(':'));
      if (!ipv4 && ipv6) {
        bootstrapStrategy = 'ipv6_only';
      } else if (!ipv6 || !allowTunnelIpv6) {
        bootstrapStrategy = 'ipv4_only';
      }
    }

    String addDialer(
      String tag, {
      required String next,
      required String pin,
      required String host,
      String? resolver,
      bool follow = false,
    }) {
      final dialTag = 'neko-dial-$tag';
      outbounds.add({
        'type': dnsDialType,
        'tag': dialTag,
        if (!follow) 'outbound': next,
        if (follow) 'route': true,
        if (pin.isNotEmpty) 'address': pin,
        if (host.isNotEmpty) 'host': host,
        'resolver': ?resolver,
        if (resolver != null) 'strategy': bootstrapStrategy,
      });
      return dialTag;
    }

    void addBootstrap(String tag, String value, String address) {
      final endpoint = DnsEndpoint.parse(value);
      final pin = dnsPinnedAddress(address);
      if (endpoint.isLocal || endpoint.needsResolution != pin.isNotEmpty) {
        throw const FormatException('引导 DNS 需要明确的连接 IP');
      }
      servers.add(
        endpoint.config(
          tag,
          pin.isEmpty
              ? directTag
              : addDialer(tag, next: directTag, pin: pin, host: endpoint.host),
        ),
      );
    }

    void setBootstrapBackup(String tag, String backup, {String? inherit}) {
      if (backup.isEmpty) return;
      final index = servers.indexWhere((server) => server['tag'] == tag);
      if (index < 0 && inherit == null) {
        addBootstrap(tag, backup, '');
        return;
      }
      final primary = inherit ?? '$tag-transport';
      final fallback = '$tag-fallback';
      if (index >= 0) servers[index] = {...servers[index], 'tag': primary};
      addBootstrap(fallback, backup, '');
      servers.add({
        'tag': tag,
        'type': 'neko-dns-observed',
        'server': primary,
        'fallback': fallback,
      });
    }

    if (explicit || useCustom) {
      if (settings.bootstrapServerOverride.isNotEmpty) {
        addBootstrap(
          dnsUpstreamBootstrap,
          settings.bootstrapServerOverride,
          settings.bootstrapAddress,
        );
      } else if (wireGuard != null && wireGuard.dns.isNotEmpty) {
        servers.add({
          'tag': dnsUpstreamBootstrap,
          'type': 'neko-wireguard-dns',
          'servers': wireGuard.dns,
          'detour': directTag,
        });
      } else if (systemDns != null && !fullTunnel) {
        addBootstrap(dnsUpstreamBootstrap, systemDns, '');
      }
      if (settings.nodeBootstrapServer.isNotEmpty) {
        addBootstrap(
          dnsNodeBootstrap,
          settings.nodeBootstrapServer,
          settings.nodeBootstrapAddress,
        );
      }
      setBootstrapBackup(dnsUpstreamBootstrap, settings.bootstrapBackup);
      setBootstrapBackup(
        dnsNodeBootstrap,
        settings.nodeBootstrapBackup,
        inherit:
            settings.nodeBootstrapServer.isEmpty &&
                servers.any((entry) => entry['tag'] == dnsUpstreamBootstrap)
            ? dnsUpstreamBootstrap
            : null,
      );
    }
    final hasBootstrap = servers.any(
      (server) => server['tag'] == dnsUpstreamBootstrap,
    );
    final nodeResolver =
        servers.any((entry) => entry['tag'] == dnsNodeBootstrap)
        ? dnsNodeBootstrap
        : hasBootstrap
        ? dnsUpstreamBootstrap
        : null;
    if (explicit) {
      for (final outbound in outbounds) {
        if (!nodeTags.containsValue(outbound['tag'])) continue;
        final host = outbound['server'];
        if (host is! String || InternetAddress.tryParse(host) != null) continue;
        if (nodeResolver == null) {
          throw const FormatException('代理节点使用域名，请配置可用的代理节点域名解析服务器');
        }
        outbound['domain_resolver'] = {
          'server': nodeResolver,
          'strategy': bootstrapStrategy,
        };
      }
      route['default_domain_resolver'] = {'server': 'dns-direct'};
    }
    if (testOnly) return;
    final rules = (dns['rules'] as List).cast<Map<String, dynamic>>();

    Map<String, dynamic> server(
      String tag,
      String value,
      String address,
      String next,
    ) {
      var endpoint = DnsEndpoint.parse(value);
      final pin = dnsPinnedAddress(address);
      final follow = settings.upstreamRouting == DnsUpstreamRouting.followRules;
      if (endpoint.isLocal) {
        if (wireGuard != null && wireGuard.dns.isNotEmpty) {
          return {
            'tag': tag,
            'type': 'neko-wireguard-dns',
            'servers': wireGuard.dns,
            'search_domains': wireGuard.searchDomains,
            'detour': follow
                ? addDialer(tag, next: next, pin: '', host: '', follow: true)
                : next,
          };
        }
        if (systemDns == null || fullTunnel) {
          throw const FormatException('当前没有符合出站约束的系统 DNS，请填写明确的 DNS 地址');
        }
        endpoint = DnsEndpoint.parse(systemDns);
      }
      String? resolver;
      if (endpoint.needsResolution && pin.isEmpty) {
        final preset =
            value == DnsSettings.defaultDirectServer ||
            value == DnsSettings.defaultProxyServer;
        resolver = hasBootstrap
            ? dnsUpstreamBootstrap
            : legacy && preset
            ? bootstrapTag
            : null;
        if (resolver == null) {
          throw const FormatException('请配置 DNS 服务器域名解析，或为上游填写连接 IP');
        }
      }
      return endpoint.config(
        tag,
        addDialer(
          tag,
          next: next,
          pin: pin,
          host: endpoint.host,
          resolver: resolver,
          follow: follow,
        ),
      );
    }

    final backups = <String, Map<String, dynamic>>{};
    if (explicit) {
      for (final (tag, value, pin, backup, next) in [
        (
          'dns-direct',
          settings.directServer,
          settings.directAddress,
          settings.directBackup,
          directTag,
        ),
        (
          'dns-proxy',
          settings.proxyServer,
          settings.proxyAddress,
          settings.proxyBackup,
          legacy ? proxyGroupTag : directTag,
        ),
      ]) {
        if (backup.isNotEmpty) {
          backups[tag] = server('$tag-fallback', backup, '', next);
        }
        if (tag == 'dns-direct' &&
            legacy &&
            wireGuard?.dns.isNotEmpty == true &&
            !settings.useConfiguredDirect &&
            pin.isEmpty) {
          continue;
        }
        final old = servers.indexWhere((item) => item['tag'] == tag);
        servers[old] = server(tag, value, pin, next);
      }
    }
    final customTags = <(String, String, String), String>{};
    final compiledRules = <Map<String, dynamic>>[];
    final ruleTransports = <Map<String, dynamic>>[];
    for (final (index, rule) in activeRules) {
      final match = dnsRuleCondition(rule);
      final tag = switch (rule.target) {
        DnsTarget.direct => 'dns-direct',
        DnsTarget.proxy => 'dns-proxy',
        DnsTarget.custom => customTags.putIfAbsent(
          (rule.server.trim(), rule.address.trim(), rule.backup.trim()),
          () {
            final tag = 'dns-custom-${customTags.length + 1}';
            servers.add(server(tag, rule.server, rule.address, directTag));
            if (rule.backup.isNotEmpty) {
              backups[tag] = server(
                '$tag-fallback',
                rule.backup,
                '',
                directTag,
              );
            }
            return tag;
          },
        ),
      };
      final ruleTag = 'dns-rule-${index + 1}';
      ruleTransports.add({
        'tag': ruleTag,
        'type': 'neko-dns-observed',
        'server': tag,
        'rule': index + 1,
      });
      compiledRules.add({
        match.key: [match.value],
        'action': 'route',
        'server': ruleTag,
      });
    }
    rules.insertAll(0, compiledRules);
    for (var index = servers.length - 1; index >= 0; index--) {
      final entry = servers[index];
      final tag = entry['tag'] as String;
      if (!const {'dns-direct', 'dns-proxy'}.contains(tag) &&
          !tag.startsWith('dns-custom-')) {
        continue;
      }
      final transportTag = '$tag-transport';
      servers[index] = {...entry, 'tag': transportTag};
      servers.insert(index, {
        'tag': tag,
        'type': 'neko-dns-observed',
        'server': transportTag,
        if (backups.containsKey(tag)) 'fallback': '$tag-fallback',
      });
    }
    servers
      ..addAll(backups.values)
      ..addAll(ruleTransports);
  }

  static void _protectDnsDialers(
    Map<String, dynamic> config,
    List<Map<String, dynamic>> generated,
    Map<String, dynamic> generatedDns,
  ) {
    if (!generated.any((outbound) => outbound['type'] == dnsDialType) &&
        !(generatedDns['servers'] as List).whereType<Map>().any(
          (entry) => entry['type'] == 'neko-dns-observed',
        )) {
      return;
    }
    final outbounds = config['outbounds'];
    final dns = config['dns'];
    final route = config['route'];
    if (outbounds is! List || dns is! Map || route is! Map) {
      throw const ConfigCompileException('高级 JSON 与生成的 DNS 上游配置冲突');
    }
    if (dns['servers'] is! List ||
        (dns['rules'] != null && dns['rules'] is! List)) {
      throw const ConfigCompileException('高级 JSON 中的 DNS 服务器和规则须使用数组');
    }
    final outboundTags = outbounds
        .whereType<Map>()
        .map((entry) => entry['tag'])
        .toSet();
    final servers = (dns['servers'] as List?)?.whereType<Map>().toList() ?? [];
    final tags = servers.map((entry) => entry['tag']).toSet();
    final dnsRules = (dns['rules'] as List?)?.whereType<Map>() ?? const [];
    if ((dns['final'] != null && !tags.contains(dns['final'])) ||
        dnsRules.any(
          (rule) => rule['server'] != null && !tags.contains(rule['server']),
        ) ||
        servers.any(
          (entry) =>
              entry['detour'] != null &&
              !outboundTags.contains(entry['detour']),
        ) ||
        servers.any(
          (entry) =>
              entry['type'] == 'neko-dns-observed' &&
              (!tags.contains(entry['server']) ||
                  (entry['fallback'] != null &&
                      !tags.contains(entry['fallback']))),
        ) ||
        outbounds.whereType<Map>().any((entry) {
          final resolver = entry['type'] == dnsDialType
              ? entry['resolver']
              : (entry['domain_resolver'] is Map
                    ? (entry['domain_resolver'] as Map)['server']
                    : null);
          return resolver != null && !tags.contains(resolver);
        })) {
      throw const ConfigCompileException('DNS 配置引用了不存在的服务器或出站，请检查高级 JSON');
    }
    final rules = route['rules'];
    if (rules is! List) return;
    for (var index = 0; index < rules.length; index++) {
      final rule = rules[index];
      if (rule is! Map ||
          !const {'sniff', 'hijack-dns'}.contains(rule['action'])) {
        continue;
      }
      const actionKeys = {'action', 'sniffer', 'timeout'};
      final condition = <String, dynamic>{
        for (final entry in rule.entries)
          if (!actionKeys.contains(entry.key)) entry.key as String: entry.value,
      };
      rules[index] = <String, dynamic>{
        if (condition.isEmpty) ...{
          'inbound': [dnsInternalInbound],
          'invert': true,
        } else ...{
          'type': 'logical',
          'mode': 'and',
          'rules': [
            condition,
            {
              'inbound': [dnsInternalInbound],
              'invert': true,
            },
          ],
        },
        for (final entry in rule.entries)
          if (actionKeys.contains(entry.key)) entry.key as String: entry.value,
      };
    }
  }

  static CompiledConfig _compileCustom(
    AppSnapshot snapshot,
    CompileTarget target,
  ) {
    final text = snapshot.customConfig.trim();
    if (text.isEmpty) throw const ConfigCompileException('完整自定义配置为空');
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException catch (error) {
      throw ConfigCompileException(
        '自定义配置 JSON 格式错误（字符位置 ${error.offset ?? 0}）',
      );
    }
    if (decoded is! Map) {
      throw const ConfigCompileException('自定义配置根节点必须是 JSON 对象');
    }
    final config = Map<String, dynamic>.from(decoded);
    _validateDesktopProxy(config, target);
    final violations = ConfigPolicy.validate(config);
    if (violations.isNotEmpty) {
      throw ConfigCompileException(
        '自定义配置包含被禁止的能力：${violations.map((e) => e.message).toSet().join('；')}',
        violations: violations,
      );
    }
    if (config['outbounds'] is! List) {
      throw const ConfigCompileException('自定义配置必须包含 outbounds');
    }
    return CompiledConfig(
      json: config,
      encoded: const JsonEncoder.withIndent('  ').convert(config),
      warnings: const ['完整自定义配置模式：节点选择由配置本身决定。'],
      nodeTags: const {},
      proxyGroupTag: proxyTag,
      custom: true,
    );
  }

  static void _validateDesktopProxy(
    Map<String, dynamic> config,
    CompileTarget target,
  ) {
    final inbounds = config['inbounds'];
    if (target == CompileTarget.linux &&
        inbounds is List &&
        inbounds.whereType<Map>().any(
          (item) => item['set_system_proxy'] == true,
        )) {
      throw const ConfigCompileException(
        'Linux 系统代理由应用负责恢复，请移除入站的 set_system_proxy 设置并使用首页开关。',
      );
    }
  }

  static bool _isSupportedOutbound(Map<String, dynamic> outbound) {
    final type = outbound['type'];
    if (type is! String) return false;
    return !const {
      'direct',
      'block',
      'selector',
      'urltest',
      'dns',
    }.contains(type);
  }

  // Test-only engines resolve node server names through the system resolver so
  // a proxy protocol's handshake never waits for (or trusts answers from) the
  // user's DoH. Public resolvers can be slow or filtered on some networks,
  // which inflates every latency probe and marks working nodes as failed.
  static Map<String, dynamic> _buildTestDns(
    AppSnapshot snapshot,
    List<String> warnings,
    String? systemDns,
  ) {
    final dns = snapshot.settings.dnsOrDefault;
    return {
      'servers': [
        _bootstrapServer(),
        if (systemDns != null) _systemServer(systemDns),
        _dnsServer(
          tag: 'dns-direct',
          value: dns.directServer,
          detour: directTag,
          resolver: bootstrapTag,
          warnings: warnings,
        ),
      ],
      'final': 'dns-direct',
      'strategy': 'prefer_ipv4',
      'independent_cache': true,
    };
  }

  /// Plain UDP resolver using the device's own network DNS. This is what the
  /// platform (and other proxy clients) use for proxy server addresses; it is
  /// reachable before any DoH connection exists and bypasses the proxy itself.
  static Map<String, dynamic> _systemServer(String address) {
    return {
      'type': 'udp',
      'tag': systemTag,
      'server': address,
      'detour': directTag,
    };
  }

  static String? _systemDnsAddress(List<String> servers) {
    for (final raw in servers) {
      final value = raw.trim();
      final address = InternetAddress.tryParse(value);
      // Loopback stubs can point back into the TUN, and link-local IPv6
      // resolvers need an interface scope that the generated endpoint lacks.
      if (address != null &&
          !address.isLoopback &&
          !address.isLinkLocal &&
          !address.isMulticast &&
          !value.contains('%') &&
          !address.rawAddress.every((byte) => byte == 0)) {
        return address.address;
      }
    }
    return null;
  }

  /// Plain UDP resolver at a fixed address. The configured DoH servers are
  /// addressed by hostname, and Android exposes no resolv.conf, so something
  /// has to answer before any DoH connection can be opened.
  static Map<String, dynamic> _bootstrapServer() {
    return {
      'type': 'udp',
      'tag': bootstrapTag,
      'server': DnsSettings.bootstrapServer,
      'detour': directTag,
    };
  }

  static Map<String, dynamic> _buildDns(
    AppSnapshot snapshot,
    CompileTarget target,
    bool useTun,
    String proxyGroupTag,
    List<String> warnings,
    String? systemDns,
    Set<String> activeRuleSets,
  ) {
    final dns = snapshot.settings.dnsOrDefault;
    final mode = snapshot.settings.splitMode;
    final servers = <Map<String, dynamic>>[
      _bootstrapServer(),
      if (systemDns != null) _systemServer(systemDns),
    ];

    final directServer = _dnsServer(
      tag: 'dns-direct',
      value: dns.directServer,
      detour: directTag,
      resolver: bootstrapTag,
      warnings: warnings,
    );
    final proxyServer = _dnsServer(
      tag: 'dns-proxy',
      value: dns.proxyServer,
      detour: proxyGroupTag,
      resolver: 'dns-direct',
      warnings: warnings,
    );
    servers.add(directServer);
    if (dns.proxyServer != dns.directServer) {
      servers.add(proxyServer);
    } else {
      servers.add({...proxyServer, 'tag': 'dns-proxy'});
    }

    final rules = <Map<String, dynamic>>[];
    if (mode == SplitMode.rule &&
        dns.dnsRouting &&
        activeRuleSets.contains('geosite-cn')) {
      rules.add({
        'rule_set': ['geosite-cn'],
        'action': 'route',
        'server': 'dns-direct',
      });
    }

    final finalServer = mode == SplitMode.direct ? 'dns-direct' : 'dns-proxy';
    // Without TUN IPv6, advertising AAAA only sends apps into a dead route.
    final strategy =
        target == CompileTarget.android &&
            useTun &&
            !snapshot.settings.tunOrDefault.ipv6
        ? 'ipv4_only'
        : dns.strategy;
    return {
      'servers': servers,
      'rules': rules,
      'final': finalServer,
      'strategy': strategy,
      'reverse_mapping': dns.reverseMapping,
      'timeout': dns.timeout,
      'independent_cache': true,
      'cache_capacity': 4096,
    };
  }

  static Map<String, dynamic> _dnsServer({
    required String tag,
    required String value,
    required String detour,
    required String resolver,
    required List<String> warnings,
  }) {
    final parsed = _parseDnsEndpoint(value);
    if (parsed == null) {
      warnings.add('DNS 地址无效，已使用本地 DNS：$value');
      return {'type': 'local', 'tag': tag};
    }
    final result = <String, dynamic>{
      'tag': tag,
      'type': parsed.$1,
      if (parsed.$2.isNotEmpty) 'server': parsed.$2,
      if (parsed.$3 != null) 'server_port': parsed.$3,
      if (parsed.$4 != null) 'path': parsed.$4,
      'detour': detour,
    };
    if (_isDomain(parsed.$2) && parsed.$1 != 'local') {
      result['domain_resolver'] = {'server': resolver};
    }
    if (parsed.$1 == 'tls' ||
        parsed.$1 == 'https' ||
        parsed.$1 == 'quic' ||
        parsed.$1 == 'h3') {
      result['tls'] = {
        'enabled': true,
        if (_isDomain(parsed.$2)) 'server_name': parsed.$2,
      };
    }
    return result;
  }

  /// Returns (type, host, port, path).
  static (String, String, int?, String?)? _parseDnsEndpoint(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return null;
    final lower = trimmed.toLowerCase();
    if (lower == 'local') return ('local', '', null, null);
    if (!lower.contains('://')) {
      final ip = trimmed;
      if (!_looksLikeHost(ip)) return null;
      return ('udp', ip, null, null);
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.host.isEmpty) return null;
    switch (uri.scheme.toLowerCase()) {
      case 'udp':
      case 'tcp':
      case 'tls':
      case 'https':
      case 'quic':
      case 'h3':
        return (
          uri.scheme.toLowerCase(),
          uri.host,
          uri.hasPort ? uri.port : null,
          uri.scheme.toLowerCase() == 'https' ||
                  uri.scheme.toLowerCase() == 'h3'
              ? (uri.path.isEmpty ? '/dns-query' : uri.path)
              : null,
        );
      case 'http':
        return (
          'https',
          uri.host,
          uri.hasPort ? uri.port : 443,
          uri.path.isEmpty ? '/dns-query' : uri.path,
        );
      default:
        return null;
    }
  }

  static Map<String, dynamic> _buildRoute(
    AppSnapshot snapshot,
    bool useTun,
    String proxyGroupTag,
    Map<String, String> ruleNodeTags,
    List<String> warnings,
    Map<String, String> ruleSetPaths,
    Set<String> activeRuleSets,
    String? systemDns,
    Map<int, RoutingRule> editableRules,
  ) {
    final settings = snapshot.settings;
    final mode = settings.splitMode;
    final rules = <Map<String, dynamic>>[];

    if (snapshot.outboundMode == OutboundMode.wireGuardProxy) {
      rules.add({
        'inbound': [wireGuardTag],
        'action': 'reject',
      });
    }
    if (settings.dnsOrDefault.sniff) {
      rules.add({'action': 'sniff'});
    }
    if (useTun) {
      rules.add({'protocol': 'dns', 'action': 'hijack-dns'});
    }
    if (mode == SplitMode.rule &&
        snapshot.outboundMode != OutboundMode.wireGuard) {
      for (final rule in snapshot.rules) {
        if (!rule.enabled) continue;
        final built = _buildRule(
          rule,
          proxyGroupTag,
          ruleNodeTags,
          warnings,
          activeRuleSets,
        );
        if (built != null) {
          editableRules[rules.length] = rule;
          rules.add(built);
        }
      }
    }

    final needsProcess = snapshot.rules.any(
      (rule) =>
          rule.enabled &&
          rule.effectiveConditions.any(
            (condition) =>
                condition.kind == RuleKind.processName ||
                condition.kind == RuleKind.processPath,
          ),
    );
    final finalOutbound = mode == SplitMode.direct ? directTag : proxyGroupTag;

    return {
      'rules': rules,
      'final': finalOutbound,
      if (needsProcess) 'find_process': true,
      'default_domain_resolver': {
        'server': systemDns == null ? 'dns-direct' : systemTag,
      },
      if (activeRuleSets.isNotEmpty)
        'rule_set': [
          for (final tag in {...builtInRuleSetTags, ...activeRuleSets})
            if (activeRuleSets.contains(tag))
              {
                'type': 'local',
                'tag': tag,
                'format': 'binary',
                'path': ruleSetPaths[tag],
              },
        ],
    };
  }

  static Map<String, dynamic>? _buildRule(
    RoutingRule rule,
    String proxyGroupTag,
    Map<String, String> ruleNodeTags,
    List<String> warnings,
    Set<String> activeRuleSets,
  ) {
    final Map<String, dynamic> match;
    if (rule.isLogical) {
      final children = <Map<String, dynamic>>[];
      for (final condition in rule.conditions) {
        final child = _buildCondition(
          condition.kind,
          condition.value,
          rule.name,
          warnings,
          activeRuleSets,
        );
        if (child == null) return null;
        children.add(child);
      }
      if (children.length < 2) return null;
      match = {
        'type': 'logical',
        'mode': rule.logic == RuleLogic.and ? 'and' : 'or',
        'rules': children,
      };
    } else {
      final child = _buildCondition(
        rule.kind,
        rule.value,
        rule.name,
        warnings,
        activeRuleSets,
      );
      if (child == null) return null;
      match = child;
    }

    switch (rule.target) {
      case RuleTarget.proxy:
        match['action'] = 'route';
        match['outbound'] = proxyGroupTag;
      case RuleTarget.direct:
        match['action'] = 'route';
        match['outbound'] = directTag;
      case RuleTarget.block:
        match['action'] = 'reject';
      case RuleTarget.node:
        final outbound = ruleNodeTags[rule.nodeId];
        if (outbound == null) {
          warnings.add('规则「${rule.name}」指定的节点不可用，命中时将阻断。');
          match['action'] = 'reject';
        } else {
          match['action'] = 'route';
          match['outbound'] = outbound;
        }
    }
    return match;
  }

  static Map<String, dynamic>? _buildCondition(
    RuleKind kind,
    String rawValue,
    String ruleName,
    List<String> warnings,
    Set<String> activeRuleSets,
  ) {
    final values = kind == RuleKind.ruleSet
        ? splitRuleSetTags(rawValue)
        : splitRuleValues(rawValue);
    if (kind.takesValue && values.isEmpty) {
      warnings.add('规则「$ruleName」的条件为空，已跳过。');
      return null;
    }

    final match = <String, dynamic>{};
    switch (kind) {
      case RuleKind.domain:
        match['domain'] = values;
      case RuleKind.domainSuffix:
        match['domain_suffix'] = values;
      case RuleKind.domainKeyword:
        match['domain_keyword'] = values;
      case RuleKind.domainRegex:
        match['domain_regex'] = values;
      case RuleKind.privateIp:
        match['ip_is_private'] = true;
      case RuleKind.ipCidr:
        match['ip_cidr'] = values;
      case RuleKind.sourceIpCidr:
        match['source_ip_cidr'] = values;
      case RuleKind.port:
        final ports = values.map(int.tryParse).whereType<int>().toList();
        if (ports.isEmpty) return null;
        match['port'] = ports;
      case RuleKind.sourcePort:
        final ports = values.map(int.tryParse).whereType<int>().toList();
        if (ports.isEmpty) return null;
        match['source_port'] = ports;
      case RuleKind.network:
      case RuleKind.protocol:
        match[kind == RuleKind.network ? 'network' : 'protocol'] = values.first
            .toLowerCase();
      case RuleKind.processName:
        match['process_name'] = values;
      case RuleKind.processPath:
        match['process_path'] = values;
      case RuleKind.packageName:
        match['package_name'] = values;
      case RuleKind.ruleSet:
        final known = values.where(activeRuleSets.contains).toList();
        if (known.isEmpty) {
          warnings.add('规则「$ruleName」引用了不存在的规则集，已跳过。');
          return null;
        }
        if (known.length != values.length) {
          warnings.add('规则「$ruleName」包含未知规则集，已自动忽略。');
        }
        match['rule_set'] = known;
    }
    return match;
  }

  static Map<String, dynamic> _buildMixedInbound(
    AppSnapshot snapshot,
    CompileTarget target,
  ) {
    final inbound = snapshot.settings.inboundOrDefault;
    final hasAuth =
        inbound.authUsername.isNotEmpty || inbound.authPassword.isNotEmpty;
    return {
      'type': 'mixed',
      'tag': mixedTag,
      'listen': inbound.allowLan ? '0.0.0.0' : '127.0.0.1',
      'listen_port': inbound.localPort,
      if (hasAuth)
        'users': [
          {'username': inbound.authUsername, 'password': inbound.authPassword},
        ],
    };
  }

  static Map<String, dynamic> _buildTunInbound(
    AppSnapshot snapshot,
    CompileTarget target,
    List<String> warnings,
  ) {
    final tun = snapshot.settings.tunOrDefault;
    var stack = tun.stack.name;
    if (target == CompileTarget.windows && stack != 'system') {
      warnings.add('Windows 仅支持 system TUN 栈，已自动改用 system。');
      stack = 'system';
    }
    return {
      'type': 'tun',
      'tag': tunTag,
      'interface_name': switch (target) {
        CompileTarget.windows => 'NekoProxy',
        CompileTarget.android => 'tun0',
        CompileTarget.linux => 'nekoproxy0',
      },
      if (target == CompileTarget.linux) ...{
        'auto_redirect': false,
        'iproute2_table_index': 20771,
        'iproute2_rule_index': 19771,
      },
      'address': ['172.19.0.1/30', if (tun.ipv6) 'fdfe:dcba:9876::1/126'],
      'mtu': tun.mtu,
      'auto_route': tun.autoRoute,
      'strict_route': tun.strictRoute,
      'stack': stack,
      'dns_mode': 'hijack',
      if (tun.bypassLan)
        'route_exclude_address': [
          '10.0.0.0/8',
          '172.16.0.0/12',
          '192.168.0.0/16',
          '169.254.0.0/16',
          'fc00::/7',
          'fe80::/10',
        ],
    };
  }

  static bool _isDomain(String host) {
    if (host.isEmpty) return false;
    return !RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(host) &&
        !host.contains(':');
  }

  static bool _looksLikeHost(String value) {
    if (value.isEmpty || value.contains(' ')) return false;
    return _isDomain(value) ||
        RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(value);
  }

  static void _deepMerge(
    Map<String, dynamic> target,
    Map<String, dynamic> source,
    List<String> warnings,
  ) {
    for (final entry in source.entries) {
      final existing = target[entry.key];
      if (existing is Map && entry.value is Map) {
        final existingMap = Map<String, dynamic>.from(existing);
        _deepMerge(
          existingMap,
          Map<String, dynamic>.from(entry.value as Map),
          warnings,
        );
        target[entry.key] = existingMap;
      } else {
        if (existing != null) warnings.add('高级 JSON 覆盖了 ${entry.key}');
        target[entry.key] = entry.value;
      }
    }
  }
}
