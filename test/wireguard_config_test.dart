import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nekoproxy/domain/config_compiler.dart';
import 'package:nekoproxy/domain/models.dart';
import 'package:nekoproxy/services/backup_service.dart';

final _privateKey = base64Encode(List.filled(32, 1));
final _publicKey = base64Encode(List.filled(32, 2));

String _configuration(String allowed) =>
    '''
[Interface]
PrivateKey = $_privateKey
Address = 10.10.0.2/24, fd00::2/64
DNS = 10.10.0.53, fd00::53, lab.example

[Peer]
PublicKey = $_publicKey
Endpoint = 192.0.2.1:53
AllowedIPs = $allowed
PersistentKeepalive = 25
''';

AppSnapshot _snapshot(OutboundMode mode, String allowed) => AppSnapshot.empty()
  ..outboundMode = mode
  ..wireGuardProfileId = 'wg'
  ..wireGuardProfiles = [
    WireGuardProfile(
      id: 'wg',
      name: 'VPS',
      configuration: _configuration(allowed),
    ),
  ];

CompiledConfig _compile(
  AppSnapshot snapshot,
  CompileTarget target, {
  bool testOnly = false,
  List<String> systemDnsServers = const [],
}) => ConfigCompiler.compile(
  snapshot,
  target: target,
  cachePath: 'cache.db',
  testOnly: testOnly,
  systemDnsServers: systemDnsServers,
);

Subscription _proxyGroup() => Subscription(
  id: 'p',
  name: 'proxy',
  nodes: [
    ProxyNode(
      id: 'a',
      tag: 'a',
      name: 'a',
      outbound: {
        'type': 'http',
        'server': 'node.example.com',
        'server_port': 8080,
      },
    ),
  ],
);

bool _coversAddress(String prefix, String address) {
  final [network, length] = prefix.split('/');
  final targetBytes = InternetAddress(address).rawAddress;
  final networkBytes = InternetAddress(network).rawAddress;
  if (targetBytes.length != networkBytes.length) return false;
  final prefixLength = int.parse(length);
  for (var bit = 0; bit < prefixLength; bit++) {
    final mask = 1 << (7 - bit % 8);
    if ((targetBytes[bit ~/ 8] & mask) != (networkBytes[bit ~/ 8] & mask)) {
      return false;
    }
  }
  return true;
}

void main() {
  test(
    'WireGuard backups require a password and restore the original key',
    () async {
      final snapshot = _snapshot(OutboundMode.wireGuard, '0.0.0.0/0');
      await expectLater(
        BackupService.export(snapshot),
        throwsA(isA<BackupPasswordException>()),
      );
      final backup = await BackupService.export(
        snapshot,
        password: 'test-password',
      );
      expect(backup, isNot(contains(_privateKey)));
      final restored = await BackupService.import(
        backup,
        password: 'test-password',
      );
      expect(
        restored.wireGuardProfile?.configuration,
        snapshot.wireGuardProfile?.configuration,
      );
    },
  );
  test('normalizes WireGuard routes, preserves multi-peer and DNS fields', () {
    final config = WireGuardConfig.parse('''
${_configuration('10.10.0.7/24, fd00::a/64')}
[Peer]
PublicKey = $_privateKey
Endpoint = [2001:db8::1]:51820
AllowedIPs = 172.16.0.7/16
''');
    expect(config.peers, hasLength(2));
    expect(config.allowedIps, ['10.10.0.0/24', 'fd00::/64', '172.16.0.0/16']);
    expect(config.dns, ['10.10.0.53', 'fd00::53']);
    expect(config.searchDomains, ['lab.example']);
    expect(config.firstEndpoint, '192.0.2.1:53');
  });

  test('invalid profiles report errors without copying input', () {
    for (final config in [
      _configuration('10.10.0.0/33'),
      _configuration('0.0.0.0/0')
          .replaceFirst('192.0.2.1:53', '192.0.2.1:65536'),
      _configuration('0.0.0.0/0').replaceFirst('Address = ', 'PostUp = '),
    ]) {
      expect(
        () => WireGuardConfig.parse(config),
        throwsA(
          isA<FormatException>().having(
            (e) => e.toString().contains(_privateKey),
            'contains key',
            false,
          ),
        ),
      );
    }
  });

  test('standalone builds TUN without proxy subscriptions', () {
    final snapshot =
        _snapshot(OutboundMode.wireGuard, '10.10.0.0/24, fd00::/64')
          ..settings.tunEnabled = true
          ..settings.tunOrDefault.ipv6 = true;
    for (final target in CompileTarget.values) {
      final compiled = _compile(snapshot, target);
      expect(compiled.hasTunInbound, isTrue);
      expect(compiled.nodeTags, isEmpty);
      final tun = (compiled.json['inbounds'] as List).cast<Map>().singleWhere(
        (inbound) => inbound['type'] == 'tun',
      );
      expect(tun['route_address'], isNull);
      expect(tun['address'], contains('fdfe:dcba:9876::1/126'));
      expect((compiled.json['dns'] as Map)['strategy'], 'prefer_ipv4');
      expect(jsonEncode(compiled.redactedJson), isNot(contains(_privateKey)));
      expect(compiled.encoded, contains(_privateKey));
    }
  });

  test('Android WireGuard enables socket protection only with VPN active', () {
    final snapshot = _snapshot(OutboundMode.wireGuard, '0.0.0.0/0');
    expect(
      _compile(
        snapshot,
        CompileTarget.android,
      ).json['route']['auto_detect_interface'],
      isTrue,
    );
    expect(
      _compile(
        snapshot,
        CompileTarget.android,
        testOnly: true,
      ).json['route']['auto_detect_interface'],
      isFalse,
    );
    snapshot.settings.vpnEnabled = false;
    expect(
      _compile(
        snapshot,
        CompileTarget.android,
      ).json['route']['auto_detect_interface'],
      isFalse,
    );
    snapshot.settings.tunEnabled = false;
    expect(
      _compile(
        snapshot,
        CompileTarget.windows,
      ).json['route']['auto_detect_interface'],
      isTrue,
    );
  });

  test('Android dual-stack VPN respects the IPv6 setting', () {
    final snapshot = _snapshot(OutboundMode.wireGuard, '0.0.0.0/0, ::/0')
      ..settings.vpnEnabled = true;
    final compiled = _compile(snapshot, CompileTarget.android).json;
    final tun = (compiled['inbounds'] as List).cast<Map>().singleWhere(
      (inbound) => inbound['type'] == 'tun',
    );
    expect(tun['route_address'], isNull);
    expect(tun['address'], ['172.19.0.1/30']);
    expect(compiled['dns']['strategy'], 'ipv4_only');
    final endpoint = (compiled['endpoints'] as List).single as Map;
    expect(endpoint['address'], contains('fd00::2/64'));
    expect(endpoint['peers'].single['allowed_ips'], ['0.0.0.0/0', '::/0']);

    snapshot.settings.vpnEnabled = false;
    final localProxy = _compile(snapshot, CompileTarget.android);
    expect(localProxy.hasTunInbound, isFalse);
    expect(localProxy.json['dns']['strategy'], 'prefer_ipv4');
  });

  test('Windows standalone takes IPv6 from the profile', () {
    final snapshot = _snapshot(OutboundMode.wireGuard, '0.0.0.0/0, ::/0')
      ..settings.tunEnabled = true;
    final compiled = _compile(snapshot, CompileTarget.windows);
    final tun = (compiled.json['inbounds'] as List).cast<Map>().singleWhere(
      (inbound) => inbound['type'] == 'tun',
    );
    expect(tun['route_address'], isNull);
    expect(tun['address'], contains('fdfe:dcba:9876::1/126'));
    expect((compiled.json['dns'] as Map)['strategy'], 'prefer_ipv4');
  });

  test('standalone requires an IPv6 interface address to advertise IPv6', () {
    final snapshot = _snapshot(OutboundMode.wireGuard, '0.0.0.0/0, ::/0')
      ..settings.tunEnabled = true;
    final profile = snapshot.wireGuardProfiles.single;
    snapshot.settings.tunOrDefault.ipv6 = true;
    snapshot.wireGuardProfiles = [
      WireGuardProfile(
        id: profile.id,
        name: profile.name,
        configuration: profile.configuration.replaceFirst(', fd00::2/64', ''),
      ),
    ];
    final compiled = _compile(snapshot, CompileTarget.windows);
    expect((compiled.json['dns'] as Map)['strategy'], 'ipv4_only');
    final tun = (compiled.json['inbounds'] as List).cast<Map>().singleWhere(
      (inbound) => inbound['type'] == 'tun',
    );
    expect(tun['address'], ['172.19.0.1/30']);
  });

  test('standalone keeps IPv6 when the profile has no IPv4 route', () {
    final snapshot = _snapshot(OutboundMode.wireGuard, '::/0')
      ..settings.tunEnabled = true;
    for (final target in CompileTarget.values) {
      final compiled = _compile(snapshot, target);
      final tun = (compiled.json['inbounds'] as List).cast<Map>().singleWhere(
        (inbound) => inbound['type'] == 'tun',
      );
      expect(tun['route_address'], isNull);
      expect(tun['address'], contains('fdfe:dcba:9876::1/126'));
      expect((compiled.json['dns'] as Map)['strategy'], 'ipv6_only');
    }
  });

  test('IPv6-only WireGuard uses a reachable DNS when DNS is omitted', () {
    final snapshot = _snapshot(OutboundMode.wireGuard, '::/0');
    final profile = snapshot.wireGuardProfiles.single;
    snapshot.wireGuardProfiles = [
      WireGuardProfile(
        id: profile.id,
        name: profile.name,
        configuration: profile.configuration
            .replaceFirst('10.10.0.2/24, ', '')
            .replaceFirst(RegExp(r'^DNS = .*\n', multiLine: true), ''),
      ),
    ];
    Map resolver(CompileTarget target, String tag, List<String> systemDns) {
      final config = _compile(snapshot, target, systemDnsServers: systemDns);
      return (config.json['dns']['servers'] as List).cast<Map>().singleWhere(
        (server) => server['tag'] == tag,
      );
    }

    for (final target in CompileTarget.values) {
      final fallback = resolver(target, 'dns-wg-bootstrap', ['192.0.2.53']);
      expect(fallback['server'], DnsSettings.bootstrapServerIpv6);
    }
  });

  test(
    'A WG DNS resolver can be explicitly selected on the standalone path',
    () {
      final snapshot = _snapshot(OutboundMode.wireGuard, '0.0.0.0/0');
      snapshot.settings.dnsOrDefault.proxyServer = 'local';
      final compiled = _compile(snapshot, CompileTarget.windows);
      expect(
        compiled.json['dns']['servers'],
        contains(
          allOf(
            containsPair('tag', 'dns-proxy-transport'),
            containsPair('type', 'neko-wireguard-dns'),
            containsPair('detour', 'wireguard-path'),
            containsPair('servers', ['10.10.0.53']),
          ),
        ),
      );
    },
  );
  test('standalone WG DNS is the automatic same-path fallback', () {
    final snapshot = _snapshot(OutboundMode.wireGuard, '0.0.0.0/0');
    final config = _compile(snapshot, CompileTarget.android).json;
    final servers = (config['dns']['servers'] as List).cast<Map>();
    final proxy = servers.singleWhere((server) => server['tag'] == 'dns-proxy');
    final fallback = servers.singleWhere(
      (server) => server['tag'] == 'dns-proxy-fallback',
    );

    expect(proxy['fallback'], 'dns-proxy-fallback');
    expect(fallback['type'], 'neko-wireguard-dns');
    expect(fallback['servers'], ['10.10.0.53']);
    expect(fallback['detour'], 'wireguard-path');
  });
  test('explicit DNS backup takes precedence over automatic WG fallback', () {
    final snapshot = _snapshot(OutboundMode.wireGuard, '0.0.0.0/0');
    snapshot.settings.dnsOrDefault.proxyBackup =
        'https://backup.example/dns-query';
    final config = _compile(snapshot, CompileTarget.android).json;
    final servers = (config['dns']['servers'] as List).cast<Map>();
    final fallback = servers.singleWhere(
      (server) => server['tag'] == 'dns-proxy-fallback',
    );

    expect(fallback['type'], 'https');
    expect(fallback['server'], 'backup.example');
    expect(fallback['detour'], 'neko-dial-dns-proxy-fallback');
  });
  test('WG DNS is not a fallback outside the configured route scope', () {
    final snapshot = _snapshot(OutboundMode.wireGuard, '0.0.0.0/0')
      ..wireGuardNetworks = ['10.20.0.0/24'];
    final config = _compile(snapshot, CompileTarget.android).json;
    final servers = (config['dns']['servers'] as List).cast<Map>();

    expect(
      servers.any((server) => server['tag'] == 'dns-proxy-fallback'),
      isFalse,
    );
  });
  test('chained proxy DNS keeps its configured resolver path', () {
    final snapshot = _snapshot(OutboundMode.wireGuardProxy, '0.0.0.0/0')
      ..subscriptions.add(_proxyGroup());
    final config = _compile(snapshot, CompileTarget.android).json;
    final servers = (config['dns']['servers'] as List).cast<Map>();

    expect(
      servers.any(
        (server) =>
            server['tag'] == 'dns-proxy-fallback' &&
            server['type'] == 'neko-wireguard-dns',
      ),
      isFalse,
    );
  });
  test('Windows standalone forwards TUN packets after DNS hijacking', () {
    final snapshot = _snapshot(OutboundMode.wireGuard, '0.0.0.0/0, ::/0')
      ..settings.tunEnabled = true;
    final profile = snapshot.wireGuardProfiles.single;
    snapshot.wireGuardProfiles = [
      WireGuardProfile(
        id: profile.id,
        name: profile.name,
        configuration: profile.configuration.replaceFirst(
          '[Interface]',
          '[Interface]\nMTU = 1280',
        ),
      ),
    ];
    final windows = _compile(snapshot, CompileTarget.windows).json;
    final tun = (windows['inbounds'] as List).cast<Map>().singleWhere(
      (inbound) => inbound['type'] == 'tun',
    );
    expect(tun['mtu'], 1280);
    expect((windows['endpoints'] as List).single['mtu'], tun['mtu']);
    final route = windows['route'] as Map;
    final rules = (route['rules'] as List).cast<Map>();
    final hijack = rules.indexWhere((rule) => rule['action'] == 'hijack-dns');
    final packetRoute = rules.indexWhere(
      (rule) => rule['outbound'] == 'neko-wireguard',
    );
    expect(hijack, greaterThanOrEqualTo(0));
    expect(packetRoute, greaterThan(hijack));
    expect(rules[packetRoute]['ip_cidr'], ['0.0.0.0/0', '::/0']);
    expect(route['final'], 'wireguard-path');

    final android = _compile(snapshot, CompileTarget.android).json;
    expect(
      android['route']['rules'],
      isNot(contains(containsPair('outbound', 'neko-wireguard'))),
    );
  });
  test('combined retains selector and wires nodes and direct DNS through the profile', () {
    final snapshot = _snapshot(OutboundMode.wireGuardProxy, '0.0.0.0/0')
      ..subscriptions.add(_proxyGroup())
      ..rules.add(
        RoutingRule(
          id: 'pinned',
          name: '固定出口',
          kind: RuleKind.domain,
          value: 'pinned.example',
          target: RuleTarget.node,
          nodeId: 'a',
        ),
      );
    final compiled = _compile(snapshot, CompileTarget.windows);
    final out = {
      for (final item in (compiled.json['outbounds'] as List).cast<Map>())
        item['tag']: item,
    };
    expect(compiled.hasTunInbound, isFalse);
    expect(out['direct']?['protect_windows'], isNull);
    expect(out['proxy']?['outbounds'], ['node-a']);
    expect(out['node-a']?['detour'], 'wireguard-path');
    expect(out['node-a']?['domain_resolver']['server'], 'dns-wg-bootstrap');
    expect(compiled.json['route']['rules'].last, {
      'domain': ['pinned.example'],
      'action': 'route',
      'outbound': 'node-a',
    });
    expect(
      out['neko-dial-dns-direct-transport']?['outbound'],
      'wireguard-path',
    );
    expect(out['neko-dial-dns-proxy-transport']?['outbound'], 'proxy');
    expect(
      out['neko-dial-dns-proxy-transport']?['resolver'],
      'dns-wg-bootstrap',
    );
    final offline = _compile(snapshot, CompileTarget.windows, testOnly: true);
    expect(offline.hasTunInbound, isFalse);
    expect(offline.encoded, isNot(contains('protect_windows')));
    expect(offline.encoded, contains('"block_uncovered": true'));

    snapshot.outboundMode = OutboundMode.wireGuard;
    final standalone = _compile(snapshot, CompileTarget.windows);
    expect(standalone.routeRuleNames.values, contains('固定出口'));
  });

  test('chain only bypasses LAN addresses outside the WireGuard profile', () {
    const allowed = '10.2.1.1/32, 10.3.0.0/16, fd00:2::/64, 10.10.0.53/32';
    final snapshot = _snapshot(OutboundMode.wireGuardProxy, allowed)
      ..settings.tunEnabled = true
      ..settings.tunOrDefault.ipv6 = true
      ..subscriptions.add(_proxyGroup());
    final compiled = _compile(snapshot, CompileTarget.windows);
    final excluded =
        _tunInbound(compiled)['route_exclude_address'] as List<String>;
    bool bypasses(String address) =>
        excluded.any((prefix) => _coversAddress(prefix, address));
    for (final covered in ['10.2.1.1', '10.3.255.255', 'fd00:2::5']) {
      expect(bypasses(covered), isFalse, reason: covered);
    }
    for (final uncovered in [
      '10.2.1.0',
      '10.2.1.2',
      '10.4.0.0',
      '192.168.1.1',
      'fd00:3::5',
    ]) {
      expect(bypasses(uncovered), isTrue, reason: uncovered);
    }
    expect(bypasses('203.0.113.1'), isFalse);
    final endpoint = (compiled.json['endpoints'] as List).single as Map;
    expect(
      (endpoint['peers'] as List).single['allowed_ips'],
      allowed.split(', '),
    );
    final rules = (compiled.json['route'] as Map)['rules'] as List;
    final privateRule = rules.cast<Map>().singleWhere(
      (rule) => rule['ip_is_private'] == true,
    );
    expect(privateRule, {
      'ip_is_private': true,
      'action': 'route',
      'outbound': 'wireguard-path',
    });
    expect(compiled.routeRuleNames[rules.indexOf(privateRule)], '私网地址走国内路径');
    final preview = ConfigCompiler.previewRouting(
      snapshot,
      target: CompileTarget.windows,
    );
    expect(preview.coreRules, rules.take(rules.indexOf(privateRule)));
    expect(preview.activeRuleIds, contains(snapshot.rules.first.id));

    snapshot.outboundMode = OutboundMode.proxy;
    final proxy = _compile(snapshot, CompileTarget.windows);
    expect(_tunInbound(proxy)['route_exclude_address'], contains('10.0.0.0/8'));
  });

  test('chain with dual-stack default coverage has no LAN exclusions', () {
    final snapshot = _snapshot(OutboundMode.wireGuardProxy, '0.0.0.0/0, ::/0')
      ..settings.tunEnabled = true
      ..subscriptions.add(_proxyGroup());
    final compiled = _compile(snapshot, CompileTarget.windows);
    expect(_tunInbound(compiled).containsKey('route_exclude_address'), isFalse);
    expect(compiled.encoded, isNot(contains('protect_windows')));
  });

  test('equivalent /1 routes do not trigger Windows system protection', () {
    final snapshot = _snapshot(OutboundMode.wireGuard, '0.0.0.0/1, 128.0.0.0/1')
      ..settings.tunEnabled = true;
    expect(
      _compile(snapshot, CompileTarget.windows).encoded,
      isNot(contains('protect_windows')),
    );
  });

  test('standalone with TUN keeps Windows protection for single-peer default routes', () {
    final snapshot = _snapshot(OutboundMode.wireGuard, '0.0.0.0/0')
      ..settings.tunEnabled = true;
    final windows = _compile(snapshot, CompileTarget.windows);
    final android = _compile(snapshot, CompileTarget.android);
    expect(windows.hasTunInbound, isTrue);
    expect(windows.encoded, contains('protect_windows'));
    expect(android.encoded, isNot(contains('protect_windows')));
  });

  test('Windows standalone without TUN keeps only the local proxy entry', () {
    final snapshot = _snapshot(OutboundMode.wireGuard, '0.0.0.0/0');
    final windows = _compile(snapshot, CompileTarget.windows);
    expect(windows.hasTunInbound, isFalse);
    expect(windows.nodeTags, isEmpty);
    expect((windows.json['inbounds'] as List).single['type'], 'mixed');
    final route = windows.json['route'] as Map;
    expect(route['final'], 'wireguard-path');
    expect(
      (route['rules'] as List).cast<Map>().any(
        (rule) => rule['outbound'] == 'neko-wireguard',
      ),
      isFalse,
    );
    final dialer = (windows.json['outbounds'] as List).cast<Map>().singleWhere(
      (outbound) => outbound['tag'] == 'wireguard-path',
    );
    expect(dialer['endpoint'], 'neko-wireguard');
    expect(dialer['protect_windows'], isNull);
    expect(dialer['block_uncovered'], isTrue);
    expect(windows.json['dns']['final'], 'dns-proxy');
    final android = _compile(snapshot, CompileTarget.android);
    expect(android.hasTunInbound, isTrue);
    expect(android.encoded, isNot(contains('protect_windows')));
  });

  test('outbound settings round trip and old snapshots default to proxy', () {
    final snapshot = _snapshot(OutboundMode.wireGuard, '0.0.0.0/0');
    final restored = AppSnapshot.fromJson(snapshot.toJson());
    expect(restored.outboundMode, OutboundMode.wireGuard);
    expect(restored.wireGuardProfile?.name, 'VPS');
    final old = snapshot.toJson()
      ..remove('outboundMode')
      ..remove('chainProxyEnabled')
      ..remove('standaloneOutbound')
      ..remove('wireGuardGroups')
      ..remove('wireGuardProfileId')
      ..remove('wireGuardProfiles');
    expect(AppSnapshot.fromJson(old).outboundMode, OutboundMode.proxy);
  });

  test('migrates flat profiles without changing IDs or the selected stage', () {
    final old = _snapshot(OutboundMode.wireGuardProxy, '0.0.0.0/0').toJson()
      ..remove('chainProxyEnabled')
      ..remove('standaloneOutbound')
      ..remove('wireGuardGroups');
    final profiles = (old['wireGuardProfiles'] as List).cast<Map>();
    profiles.single.remove('groupId');
    final migrated = AppSnapshot.fromJson(old);
    expect(migrated.chainProxyEnabled, isTrue);
    expect(migrated.standaloneOutbound, StandaloneOutbound.singBox);
    expect(migrated.wireGuardGroups.single.id, WireGuardGroup.legacy.id);
    expect(migrated.wireGuardProfile?.id, 'wg');
    expect(migrated.wireGuardProfile?.groupId, WireGuardGroup.legacy.id);
  });
}

Map _tunInbound(CompiledConfig compiled) => (compiled.json['inbounds'] as List)
    .cast<Map>()
    .singleWhere((inbound) => inbound['type'] == 'tun');
