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

class _WireGuardPaths {
  _WireGuardPaths(this.profile, List<String>? requested, {required this.chain})
    : networks = requested == null
          ? null
          : profile.validateRoutingNetworks(requested),
      allowed = profile.usableAllowedIps {
    if (allowed.isEmpty) {
      throw const FormatException('WireGuard 没有地址族相符的 Address 和 AllowedIPs。');
    }
  }

  final WireGuardConfig profile;
  final List<String> allowed;
  final List<String>? networks;
  final bool chain;

  String get domestic => networks == null
      ? ConfigCompiler.wireGuardRouteTag
      : ConfigCompiler.wireGuardScopedTag;
  String get nodeDetour => networks == null
      ? ConfigCompiler.wireGuardRouteTag
      : ConfigCompiler.wireGuardHopTag;
}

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
    return _hasAutoCandidates == other._hasAutoCandidates &&
        proxyGroupTag == other.proxyGroupTag &&
        _sameJson(json['dns'], other.json['dns']) &&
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
  static const wireGuardRouteTag = 'wireguard-path';
  static const wireGuardScopedTag = 'wireguard-scoped';
  static const wireGuardHopTag = 'wireguard-first-hop';
  static const wireGuardBootstrapDns = 'dns-wg-bootstrap';
  static const physicalTag = 'neko-physical';
  static const wireGuardBootstrapTag = 'neko-wireguard-bootstrap';
  static const unavailableTag = 'neko-proxy-unavailable';

  static bool _usesRuleNode(
    AppSnapshot snapshot,
    RoutingRule rule,
    String nodeId,
  ) =>
      snapshot.settings.splitMode == SplitMode.rule &&
      rule.enabled &&
      rule.target == RuleTarget.node &&
      rule.nodeId == nodeId;

  static String nodeTag(ProxyNode node) => 'node-${node.id}';

  static Iterable<ProxyNode> ruleTargetNodes(AppSnapshot snapshot) =>
      _ruleTargetNodes(snapshot, _generatedNodes(snapshot));

  static Iterable<ProxyNode> _generatedNodes(AppSnapshot snapshot) sync* {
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
  ) => snapshot.useCustomConfig ? const [] : nodes;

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

  static _WireGuardPaths? _wireGuardPaths(
    AppSnapshot snapshot, {
    required bool direct,
    bool allowMissing = false,
  }) {
    if (direct || snapshot.outboundMode == OutboundMode.proxy) return null;
    final profile = snapshot.wireGuardProfile;
    if (profile == null) {
      if (allowMissing) return null;
      throw const ConfigCompileException('请选择 WireGuard 配置。');
    }
    try {
      return _WireGuardPaths(
        profile.parse(),
        snapshot.wireGuardNetworks,
        chain: snapshot.outboundMode == OutboundMode.wireGuardProxy,
      );
    } on FormatException catch (error) {
      throw ConfigCompileException(error.message);
    }
  }

  static CompiledConfig compile(
    AppSnapshot snapshot, {
    required CompileTarget target,
    required String cachePath,
    Map<String, String>? ruleSetPaths,
    String? logPath,
    bool testOnly = false,
    bool dnsProbeOnly = false,
    List<String> systemDnsServers = const [],
  }) {
    if (snapshot.useCustomConfig) {
      if (dnsProbeOnly) {
        throw const ConfigCompileException('请先连接完整自定义配置再查询 DNS。');
      }
      if (testOnly) {
        throw const ConfigCompileException('完整自定义配置无法映射节点标签，未连接时不能测速，请先连接。');
      }
      return _compileCustom(snapshot, target);
    }

    final directMode =
        !testOnly && snapshot.settings.splitMode == SplitMode.direct;
    final wireGuard = _wireGuardPaths(snapshot, direct: directMode);
    final wireGuardOnly = wireGuard != null && !wireGuard.chain;

    final nodes = directMode
        ? <ProxyNode>[]
        : _generatedNodes(snapshot)
              .where(
                (node) =>
                    !wireGuardOnly ||
                    snapshot.rules.any(
                      (rule) => _usesRuleNode(snapshot, rule, node.id),
                    ),
              )
              .toList();
    if (nodes.isEmpty && !wireGuardOnly && !dnsProbeOnly && !directMode) {
      throw const ConfigCompileException('没有可用的节点，请先导入订阅或节点。');
    }

    final warnings = <String>[];
    final settings = snapshot.settings;
    final useTun =
        !testOnly &&
        !dnsProbeOnly &&
        (target == CompileTarget.android
            ? settings.vpnEnabled
            : settings.tunEnabled);
    final selectionAuto =
        !wireGuardOnly && settings.selectionMode == SelectionMode.auto;
    final autoNodes = autoCandidates(nodes, snapshot.subscriptions).toList();
    final useAuto = selectionAuto && autoNodes.isNotEmpty;
    if (selectionAuto && autoNodes.isEmpty) {
      warnings.add('自动选择没有候选节点，已暂时使用手动选择。');
    }
    final proxyGroupTag = wireGuardOnly && !testOnly
        ? wireGuard.domestic
        : nodes.isEmpty
        ? (directMode || testOnly ? directTag : unavailableTag)
        : (useAuto ? autoTag : proxyTag);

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
    if (proxyGroupTag == unavailableTag) {
      outbounds.add({'type': 'block', 'tag': unavailableTag});
    }

    if (!wireGuardOnly && nodes.isNotEmpty) {
      outbounds.add({
        'type': 'selector',
        'tag': proxyTag,
        'outbounds': [for (final node in nodes) nodeTags[node.id]!],
        'default': selectedTag,
      });
    }

    if (!testOnly && !wireGuardOnly && autoNodes.isNotEmpty) {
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
    final availableRuleSets =
        ruleSetPaths ??
        {
          for (final tag in builtInRuleSetTags)
            tag: _ruleSetPath(ruleSetDirectory(cachePath), '$tag.srs'),
        };
    final activeRuleSets = !testOnly && settings.splitMode == SplitMode.rule
        ? snapshot.activeRuleSetTags(availableRuleSets.containsKey)
        : const <String>{};
    final dns = _buildDns(snapshot, target, useTun);
    final editableRules = <int, RoutingRule>{};
    final route = testOnly
        ? <String, dynamic>{
            'final': wireGuardOnly ? wireGuardRouteTag : proxyTag,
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
            editableRules,
            wireGuard: wireGuard,
          );
    final inbounds = <Map<String, dynamic>>[
      if (!testOnly && !dnsProbeOnly) _buildMixedInbound(snapshot, target),
      if (useTun) _buildTunInbound(snapshot, target, warnings),
    ];
    // VpnService protects Android sockets when a TUN is active. Without a
    // TUN, Android already routes sockets through the system default network.
    route['auto_detect_interface'] =
        (target == CompileTarget.windows && wireGuard != null) ||
        _hasTunInbound(inbounds);

    final config = <String, dynamic>{
      'log': testOnly || dnsProbeOnly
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
      if (!testOnly && !dnsProbeOnly)
        'experimental': {
          'cache_file': {'enabled': true, 'path': cachePath},
        },
    };

    if (wireGuard != null) {
      _applyWireGuard(
        wireGuard,
        config,
        route,
        outbounds,
        inbounds,
        nodeTags.values.toList(),
        only: wireGuardOnly,
        target: target,
        tunIpv6Enabled: settings.tunOrDefault.ipv6,
        systemDns: systemDns,
      );
    }
    try {
      _applyDnsSettings(
        snapshot,
        dns,
        outbounds,
        nodeTags,
        systemDns,
        wireGuard,
        proxyGroupTag: proxyGroupTag,
        activeRuleSets: activeRuleSets,
        testOnly: testOnly,
        warnings: warnings,
      );
    } on FormatException catch (error) {
      throw ConfigCompileException(error.message);
    }
    _validateDesktopProxy(config, target);
    final violations = ConfigPolicy.validate(config);
    if (violations.isNotEmpty) {
      throw ConfigCompileException(
        '配置包含不支持的设置：${violations.map((e) => e.message).toSet().join('；')}',
        violations: violations,
      );
    }
    return CompiledConfig(
      json: config,
      encoded: const JsonEncoder.withIndent('  ').convert(config),
      warnings: warnings,
      nodeTags: nodeTags,
      proxyGroupTag: proxyGroupTag,
      custom: false,
      hasGeneratedProxyOutbounds: !wireGuardOnly && nodes.isNotEmpty,
      hasAutoCandidates: autoNodes.isNotEmpty,
      routeRuleNames: Map.unmodifiable({
        for (final entry in editableRules.entries) entry.key: entry.value.name,
      }),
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
    final overridden = snapshot.useCustomConfig;
    final activeDnsIds = <String>{};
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
      final direct = snapshot.settings.splitMode == SplitMode.direct;
      final profile = _wireGuardPaths(
        snapshot,
        direct: direct,
        allowMissing: true,
      );
      final proxyGroup = direct
          ? directTag
          : snapshot.outboundMode == OutboundMode.wireGuard
          ? profile?.domestic ?? unavailableTag
          : nodes.isEmpty
          ? unavailableTag
          : snapshot.settings.selectionMode == SelectionMode.auto &&
                hasAutoGroup
          ? autoTag
          : proxyTag;
      final active = snapshot.activeRuleSetTags(paths.containsKey);
      if (snapshot.settings.splitMode == SplitMode.rule) {
        for (final rule in snapshot.rules) {
          if (rule.enabled &&
              rule.routesDns &&
              _buildMatch(rule, [], active) != null) {
            activeDnsIds.add(rule.id);
          }
        }
      }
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
        active,
        editable,
        wireGuard: profile,
      );
      config = {'route': route};
    }
    final route = config['route'];
    final rules = route is Map ? route['rules'] : null;
    final outbounds = config['outbounds'];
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
      activeRuleIds: {
        if (!overridden) ...activeDnsIds,
        for (final rule in editable.values) rule.id,
      },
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
    _WireGuardPaths paths,
    Map<String, dynamic> config,
    Map<String, dynamic> route,
    List<Map<String, dynamic>> outbounds,
    List<Map<String, dynamic>> inbounds,
    List<String> nodes, {
    required bool only,
    required CompileTarget target,
    required bool tunIpv6Enabled,
    required String? systemDns,
  }) {
    final profile = paths.profile;
    final allowed = paths.allowed;
    final networks = paths.networks;
    final ipv4 = allowed.any((value) => !value.contains(':'));
    final ipv6 = allowed.any((value) => value.contains(':'));
    final tunIpv6 =
        ipv6 && (target != CompileTarget.android || !ipv4 || tunIpv6Enabled);
    final protected =
        only &&
        networks == null &&
        target == CompileTarget.windows &&
        _hasTunInbound(inbounds) &&
        profile.windowsProtection;
    final rules = (route['rules'] as List?)?.cast<Map<String, dynamic>>();
    if (protected &&
        (rules?.any(
              (rule) =>
                  rule['outbound'] == directTag ||
                  nodes.contains(rule['outbound']),
            ) ??
            false)) {
      throw const ConfigCompileException(
        'Windows WireGuard 断网保护不能与物理直连或独立代理规则同时使用。',
      );
    }
    final domainPeer = profile.peers.any(
      (peer) => InternetAddress.tryParse(peer['address'] as String) == null,
    );
    final endpoint = profile.toEndpoint(
      wireGuardTag,
      resolver: domainPeer ? wireGuardBootstrapTag : null,
    );
    if (protected) endpoint.putIfAbsent('mtu', () => 1408);
    config['endpoints'] = [endpoint];
    outbounds.add({
      'type': 'neko-wireguard-route',
      'tag': wireGuardRouteTag,
      'endpoint': wireGuardTag,
      'physical': directTag,
      'allowed_ips': allowed,
      'scope': ?networks,
      'block_uncovered': true,
      if (protected) 'protect_windows': true,
    });
    if (networks != null) {
      outbounds.add({
        'type': 'neko-wireguard-route',
        'tag': wireGuardScopedTag,
        'endpoint': wireGuardTag,
        'physical': directTag,
        'allowed_ips': allowed,
        'scope': networks,
        'fallback_outside_scope': true,
      });
      if (paths.chain) {
        final hop = Map<String, dynamic>.of(outbounds.last)
          ..['tag'] = wireGuardHopTag;
        outbounds.add(hop);
      }
    }
    final dns = config['dns'] as Map<String, dynamic>;
    final servers = (dns['servers'] as List).cast<Map<String, dynamic>>();
    if (domainPeer) {
      servers.add(
        DnsEndpoint(
          'udp',
          systemDns ?? DnsSettings.bootstrapServer,
          null,
          null,
        ).config(wireGuardBootstrapTag, directTag),
      );
    }
    for (final inbound in inbounds.where((item) => item['type'] == 'tun')) {
      final lanBypass = inbound['route_exclude_address'] as List<String>?;
      if (lanBypass == null) continue;
      final remaining = subtractRoutePrefixes(lanBypass, networks ?? allowed);
      if (remaining.isEmpty) {
        inbound.remove('route_exclude_address');
      } else {
        inbound['route_exclude_address'] = remaining;
      }
    }
    if (!only || networks != null) return;
    if (!ipv4) {
      dns['strategy'] = 'ipv6_only';
    } else if (_hasTunInbound(inbounds) ? !tunIpv6 : !ipv6) {
      dns['strategy'] = 'ipv4_only';
    }
    for (final inbound in inbounds.where((item) => item['type'] == 'tun')) {
      final addresses = inbound['address'] as List<String>;
      if (!tunIpv6) {
        addresses.removeWhere((value) => value.contains(':'));
      } else if (!addresses.any((value) => value.contains(':'))) {
        addresses.add('fdfe:dcba:9876::1/126');
      }
      if (!protected) continue;
      inbound['auto_route'] = true;
      inbound.remove('route_exclude_address');
      inbound['mtu'] = endpoint['mtu'];
      // Keep the packet-forwarding path for the protected Windows fallback.
      rules?.add({
        'inbound': [tunTag],
        'ip_cidr': [
          for (final prefix in allowed)
            if (tunIpv6 || !prefix.contains(':')) prefix,
        ],
        'action': 'route',
        'outbound': wireGuardTag,
      });
    }
  }

  static bool _wireGuardCovers(String ip, List<String> prefixes) {
    final bits = ip.contains(':') ? 128 : 32;
    return subtractRoutePrefixes(['$ip/$bits'], prefixes).isEmpty;
  }

  static const _privateResolverNetworks = [
    '10.0.0.0/8',
    '100.64.0.0/10',
    '169.254.0.0/16',
    '172.16.0.0/12',
    '192.168.0.0/16',
    'fc00::/7',
    'fe80::/10',
  ];

  static void _applyDnsSettings(
    AppSnapshot snapshot,
    Map<String, dynamic> dns,
    List<Map<String, dynamic>> outbounds,
    Map<String, String> nodeTags,
    String? systemDns,
    _WireGuardPaths? wireGuard, {
    required String proxyGroupTag,
    required Set<String> activeRuleSets,
    required bool testOnly,
    required List<String> warnings,
  }) {
    final settings = snapshot.settings.dnsOrDefault;
    final mode = snapshot.settings.splitMode;
    final chain = wireGuard?.chain ?? false;
    final homeTag = wireGuard?.domestic ?? directTag;
    final rules = (dns['rules'] as List).cast<Map<String, dynamic>>();
    final servers = (dns['servers'] as List).cast<Map<String, dynamic>>();

    String fixedDialer(
      String tag,
      String outbound,
      String pin,
      String? bootstrap, {
      String? strategy,
    }) {
      final dialTag = 'neko-dial-$tag';
      outbounds.add({
        'type': dnsDialType,
        'tag': dialTag,
        'outbound': outbound,
        if (pin.isNotEmpty) 'address': pin,
        'resolver': ?bootstrap,
        'strategy': ?strategy,
      });
      return dialTag;
    }

    void observed(
      String tag,
      String primary, {
      String? fallback,
      int? rule,
      String? ruleId,
      bool keepWireGuardBranch = false,
    }) {
      servers.add({
        'tag': tag,
        'type': 'neko-dns-observed',
        'server': primary,
        'fallback': ?fallback,
        'rule': ?rule,
        'rule_id': ?ruleId,
        if (keepWireGuardBranch) 'keep_wireguard_branch': true,
      });
    }

    final physicalBootstrap = systemDns ?? DnsSettings.bootstrapServer;
    String addBootstrap(
      String tag,
      String value,
      String pin,
      String backup,
      String outbound,
    ) {
      final endpoint = DnsEndpoint.parse(value);
      final address = dnsPinnedAddress(pin);
      if (endpoint.isLocal || endpoint.needsResolution != address.isNotEmpty) {
        throw const FormatException('引导 DNS 需要明确的连接 IP');
      }
      final transport = backup.isEmpty ? tag : '$tag-transport';
      servers.add(
        endpoint.config(
          transport,
          fixedDialer(transport, outbound, address, null),
        ),
      );
      if (backup.isNotEmpty) {
        final secondary = DnsEndpoint.parse(backup);
        if (secondary.isLocal || secondary.needsResolution) {
          throw const FormatException('备用引导 DNS 需要 IP 地址');
        }
        servers.add(secondary.config('$tag-fallback', outbound));
        observed(tag, transport, fallback: '$tag-fallback');
      }
      return tag;
    }

    addBootstrap(
      dnsUpstreamBootstrap,
      settings.bootstrapServerOverride.isEmpty
          ? physicalBootstrap
          : settings.bootstrapServerOverride,
      settings.bootstrapAddress,
      settings.bootstrapBackup,
      directTag,
    );

    String? tunnelBootstrap;
    String? tunnelStrategy;
    if (wireGuard != null) {
      final prefixes = wireGuard.networks ?? wireGuard.allowed;
      final v4 = prefixes.any((prefix) => !prefix.contains(':'));
      final v6 = prefixes.any((prefix) => prefix.contains(':'));
      tunnelStrategy = !v4
          ? 'ipv6_only'
          : !v6
          ? 'ipv4_only'
          : 'prefer_ipv4';
      final usable = wireGuard.profile.dns
          .where((ip) => _wireGuardCovers(ip, prefixes))
          .toList();
      if (usable.isNotEmpty) {
        tunnelBootstrap = wireGuardBootstrapDns;
        servers.add({
          'tag': tunnelBootstrap,
          'type': 'neko-wireguard-dns',
          'servers': usable,
          'detour': wireGuardRouteTag,
        });
      } else {
        for (final ip in [
          DnsSettings.bootstrapServer,
          DnsSettings.bootstrapServerIpv6,
        ]) {
          if (_wireGuardCovers(ip, prefixes)) {
            tunnelBootstrap = addBootstrap(
              wireGuardBootstrapDns,
              ip,
              '',
              '',
              wireGuardRouteTag,
            );
            break;
          }
        }
      }
    }

    final explicitNodeResolver =
        settings.nodeBootstrapServer.isNotEmpty ||
        settings.nodeBootstrapBackup.isNotEmpty;
    final nodeResolver = explicitNodeResolver
        ? addBootstrap(
            dnsNodeBootstrap,
            settings.nodeBootstrapServer.isEmpty
                ? physicalBootstrap
                : settings.nodeBootstrapServer,
            settings.nodeBootstrapAddress,
            settings.nodeBootstrapBackup,
            directTag,
          )
        : chain
        ? tunnelBootstrap ??
              (wireGuard?.networks != null ? dnsUpstreamBootstrap : null)
        : dnsUpstreamBootstrap;
    final chainedNodes = <String>{};
    if (wireGuard?.networks != null && chain && nodeResolver != null) {
      outbounds.singleWhere(
        (item) => item['tag'] == wireGuardHopTag,
      )['resolver'] = nodeResolver;
    }
    for (final node in outbounds) {
      if (!nodeTags.containsValue(node['tag'])) continue;
      if (chain) {
        node['detour'] = wireGuard?.nodeDetour;
        chainedNodes.add(node['tag'] as String);
      }
      final host = node['server'];
      if (host is! String || InternetAddress.tryParse(host) != null) continue;
      if (nodeResolver == null) {
        throw const FormatException('请配置第二跳节点的独立引导，或为节点填写 IP。');
      }
      if (chain && wireGuard?.networks != null) continue;
      node['domain_resolver'] = {
        'server': nodeResolver,
        if (chain && !explicitNodeResolver) 'strategy': tunnelStrategy,
      };
    }

    final definitions = <(String, String, String, String), String>{};
    String resolverFor(String tag, RuleResolver resolver, String outbound) {
      return definitions.putIfAbsent(
        (resolver.server, resolver.address, resolver.backup, outbound),
        () {
          final usesWg =
              outbound == wireGuardRouteTag ||
              outbound == wireGuardScopedTag ||
              chainedNodes.contains(outbound) ||
              (chain && outbound == proxyGroupTag);
          void upstream(String transport, String value, String pin) {
            var endpoint = DnsEndpoint.parse(value, upgradeSavedHttp: true);
            final directTunnel =
                outbound == wireGuardRouteTag || outbound == wireGuardScopedTag;
            if (endpoint.isLocal) {
              if (directTunnel && wireGuard != null) {
                final prefixes = wireGuard.networks ?? wireGuard.allowed;
                final serversInTunnel = wireGuard.profile.dns
                    .where((ip) => _wireGuardCovers(ip, prefixes))
                    .toList();
                if (serversInTunnel.isEmpty) {
                  throw const FormatException(
                    'WireGuard 配置中的 DNS 地址须同时匹配代理网段、AllowedIPs 和接口地址族。',
                  );
                }
                servers.add({
                  'tag': transport,
                  'type': 'neko-wireguard-dns',
                  'servers': serversInTunnel,
                  if (wireGuard.profile.searchDomains.isNotEmpty)
                    'search_domains': wireGuard.profile.searchDomains,
                  'detour': wireGuardRouteTag,
                });
                return;
              }
              if (outbound != directTag) {
                throw const FormatException('非物理直连路径需要明确的 DNS 上游地址。');
              }
              endpoint = DnsEndpoint.parse(physicalBootstrap);
            }
            final address = dnsPinnedAddress(pin);
            if (address.isNotEmpty && !endpoint.needsResolution) {
              throw const FormatException('连接 IP 仅用于域名形式的 DNS。');
            }
            final candidate = address.isEmpty ? endpoint.host : address;
            if (directTunnel &&
                wireGuard != null &&
                wireGuard.profile.dns.contains(candidate) &&
                _wireGuardCovers(candidate, _privateResolverNetworks) &&
                !_wireGuardCovers(
                  candidate,
                  wireGuard.networks ?? wireGuard.allowed,
                )) {
              throw FormatException(
                'WireGuard 私网 DNS $candidate 超出所选网段或 AllowedIPs。',
              );
            }
            final bootstrap = endpoint.needsResolution && address.isEmpty
                ? (usesWg
                      ? tunnelBootstrap ??
                            (wireGuard?.networks != null
                                ? dnsUpstreamBootstrap
                                : null)
                      : dnsUpstreamBootstrap)
                : null;
            if (endpoint.needsResolution &&
                address.isEmpty &&
                bootstrap == null) {
              throw const FormatException(
                'WireGuard 路径缺少可用的 DNS 引导，请为上游填写连接 IP。',
              );
            }
            servers.add(
              endpoint.config(
                transport,
                fixedDialer(
                  transport,
                  outbound,
                  address,
                  bootstrap,
                  strategy: outbound == wireGuardRouteTag && bootstrap != null
                      ? tunnelStrategy
                      : null,
                ),
              ),
            );
          }

          upstream('$tag-transport', resolver.server, resolver.address);
          if (resolver.backup.isNotEmpty) {
            upstream('$tag-fallback', resolver.backup, '');
          }
          final wireGuardFallbackDns =
              resolver.server.trim().toLowerCase() != 'local' &&
                  outbound == wireGuardRouteTag &&
                  wireGuard != null
              ? wireGuard.profile.dns
                    .where(
                      (ip) => _wireGuardCovers(
                        ip,
                        wireGuard.networks ?? wireGuard.allowed,
                      ),
                    )
                    .toList()
              : const <String>[];
          final automaticFallback =
              resolver.backup.isEmpty && wireGuardFallbackDns.isNotEmpty
              ? '$tag-fallback'
              : null;
          final wireGuardFallbackDomains =
              wireGuard?.profile.searchDomains ?? const <String>[];
          if (automaticFallback != null) {
            servers.add({
              'tag': automaticFallback,
              'type': 'neko-wireguard-dns',
              'servers': wireGuardFallbackDns,
              if (wireGuardFallbackDomains.isNotEmpty)
                'search_domains': wireGuardFallbackDomains,
              'detour': wireGuardRouteTag,
            });
          }
          observed(
            tag,
            '$tag-transport',
            fallback: resolver.backup.isNotEmpty
                ? '$tag-fallback'
                : automaticFallback,
            keepWireGuardBranch: usesWg && wireGuard?.networks != null,
          );
          return tag;
        },
      );
    }

    final domestic = RuleResolver(
      settings.directServer,
      address: settings.directAddress,
      backup: settings.directBackup,
    );
    final international = RuleResolver(
      settings.proxyServer,
      address: settings.proxyAddress,
      backup: settings.proxyBackup,
    );
    final useDomestic = testOnly || mode == SplitMode.direct;
    dns['final'] = useDomestic
        ? resolverFor('dns-direct', domestic, homeTag)
        : resolverFor('dns-proxy', international, proxyGroupTag);
    if (!useDomestic && mode == SplitMode.rule) {
      resolverFor('dns-direct', domestic, homeTag);
    }
    if (testOnly || mode != SplitMode.rule) return;
    for (final (index, rule) in snapshot.rules.indexed) {
      if (!rule.enabled) continue;
      if (!rule.supportsDns &&
          (rule.scope == RuleScope.dns || rule.resolver != null)) {
        throw FormatException('「${rule.name}」包含仅连接可用的条件，DNS 需要独立的域名规则。');
      }
      if (!rule.routesDns) continue;
      final match = _buildMatch(rule, warnings, activeRuleSets);
      if (match == null) continue;
      final outbound = _ruleOutbound(
        rule,
        homeTag,
        proxyGroupTag,
        nodeTags,
        wireGuard != null,
      );
      if (outbound != null &&
          outbound != wireGuardRouteTag &&
          outbounds.any((entry) => entry['protect_windows'] == true)) {
        throw FormatException('Windows 断网保护与 DNS 规则「${rule.name}」的出站冲突。');
      }
      if (outbound == null) {
        rules.add({...match, 'action': 'reject'});
        continue;
      }
      final isDomestic =
          rule.target == RuleTarget.direct ||
          rule.target == RuleTarget.physical;
      final tag = resolverFor(
        'dns-policy-$index',
        rule.resolver ?? (isDomestic ? domestic : international),
        outbound,
      );
      final observedTag = 'dns-rule-${index + 1}';
      observed(observedTag, tag, rule: index + 1, ruleId: rule.id);
      rules.add({...match, 'action': 'route', 'server': observedTag});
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

  static Map<String, dynamic> _buildDns(
    AppSnapshot snapshot,
    CompileTarget target,
    bool useTun,
  ) {
    final dns = snapshot.settings.dnsOrDefault;
    // Without TUN IPv6, advertising AAAA only sends apps into a dead route.
    final strategy =
        target == CompileTarget.android &&
            useTun &&
            !snapshot.settings.tunOrDefault.ipv6
        ? 'ipv4_only'
        : dns.strategy;
    return {
      'servers': <Map<String, dynamic>>[],
      'rules': <Map<String, dynamic>>[],
      'strategy': strategy,
      'reverse_mapping': dns.reverseMapping,
      'timeout': dns.timeout,
      'independent_cache': true,
      'cache_capacity': 4096,
    };
  }

  static Map<String, dynamic> _buildRoute(
    AppSnapshot snapshot,
    bool useTun,
    String proxyGroupTag,
    Map<String, String> ruleNodeTags,
    List<String> warnings,
    Map<String, String> ruleSetPaths,
    Set<String> activeRuleSets,
    Map<int, RoutingRule> editableRules, {
    required _WireGuardPaths? wireGuard,
  }) {
    final settings = snapshot.settings;
    final mode = settings.splitMode;
    final rules = <Map<String, dynamic>>[];

    final homeTag = wireGuard?.domestic ?? directTag;
    if (wireGuard != null) {
      rules.add({
        'inbound': [wireGuardTag],
        'action': 'reject',
      });
    }
    if (settings.dnsOrDefault.sniff) {
      rules.add({'action': 'sniff'});
    }
    if (useTun ||
        (wireGuard != null &&
            snapshot.outboundMode == OutboundMode.wireGuard)) {
      rules.add({'port': 53, 'action': 'hijack-dns'});
    }
    if (mode == SplitMode.rule) {
      for (final rule in snapshot.rules) {
        if (!rule.enabled || !rule.routesConnections) continue;
        final built = _buildMatch(rule, warnings, activeRuleSets);
        if (built != null) {
          final outbound = _ruleOutbound(
            rule,
            homeTag,
            proxyGroupTag,
            ruleNodeTags,
            wireGuard != null,
          );
          if (outbound == null && rule.target != RuleTarget.block) {
            warnings.insert(
              0,
              rule.target == RuleTarget.node
                  ? '规则「${rule.name}」指定的节点不可用，匹配时会阻断连接。'
                  : '规则「${rule.name}」指定的路径不可用，匹配时会阻断连接。',
            );
          }
          built['action'] = outbound == null ? 'reject' : 'route';
          if (outbound != null) built['outbound'] = outbound;
          editableRules[rules.length] = rule;
          rules.add(built);
        }
      }
    }

    final needsProcess =
        mode == SplitMode.rule &&
        snapshot.rules.any(
          (rule) =>
              rule.enabled &&
              rule.routesConnections &&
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

  static String? _ruleOutbound(
    RoutingRule rule,
    String homeTag,
    String proxyGroupTag,
    Map<String, String> nodeTags,
    bool hasWireGuard,
  ) => switch (rule.target) {
    RuleTarget.proxy => proxyGroupTag == unavailableTag ? null : proxyGroupTag,
    RuleTarget.direct => homeTag,
    RuleTarget.physical => directTag,
    RuleTarget.wireGuard => hasWireGuard ? wireGuardRouteTag : null,
    RuleTarget.block => null,
    RuleTarget.node => nodeTags[rule.nodeId],
  };

  static Map<String, dynamic>? _buildMatch(
    RoutingRule rule,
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
        match['domain'] = values.map(dnsDomain).toList();
      case RuleKind.domainSuffix:
        match['domain_suffix'] = values
            .map(
              (value) => value.startsWith('.')
                  ? '.${dnsDomain(value.substring(1))}'
                  : dnsDomain(value),
            )
            .toList();
      case RuleKind.domainKeyword:
        match['domain_keyword'] = values
            .map((value) => value.toLowerCase())
            .toList();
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
}
