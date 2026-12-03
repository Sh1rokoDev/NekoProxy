import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nekoproxy/domain/config_compiler.dart';
import 'package:nekoproxy/domain/models.dart';

AppSnapshot _fixture(OutboundMode mode, SplitMode split, {String? allowed}) {
  final key = base64Encode(List.filled(32, 1));
  final snapshot = AppSnapshot.empty()
    ..outboundMode = mode
    ..subscriptions = [
      Subscription(
        id: 'group',
        name: 'Example',
        nodes: [
          ProxyNode(
            id: 'hop',
            name: 'Second hop',
            tag: 'hop',
            outbound: {
              'type': 'http',
              'server': '10.67.0.5',
              'server_port': 8080,
            },
          ),
        ],
      ),
    ]
    ..wireGuardProfileId = 'wg'
    ..wireGuardProfiles = [
      WireGuardProfile(
        id: 'wg',
        name: 'Fixture',
        configuration:
            '''
[Interface]
PrivateKey = $key
Address = 10.67.0.2/24, fd67::2/64
DNS = 10.67.0.53
[Peer]
PublicKey = $key
Endpoint = 192.0.2.12:51820
AllowedIPs = ${allowed ?? '0.0.0.0/0, ::/0'}
''',
      ),
    ]
    ..rules = [
      RoutingRule(
        id: 'domestic',
        name: '国内网站',
        kind: RuleKind.domainSuffix,
        value: 'example.cn',
        target: RuleTarget.direct,
      ),
    ];
  snapshot.settings
    ..splitMode = split
    ..tunEnabled = false
    ..dns = DnsSettings(
      directServer: '10.67.0.53',
      proxyServer: 'https://192.0.2.44/dns-query',
    );
  return snapshot;
}

CompiledConfig _compile(
  AppSnapshot snapshot, {
  CompileTarget target = CompileTarget.windows,
}) => ConfigCompiler.compile(
  snapshot,
  target: target,
  cachePath: 'routing-test.db',
  ruleSetPaths: const {},
);

Map _byTag(List items, String tag) =>
    items.cast<Map>().singleWhere((entry) => entry['tag'] == tag);

String _resolverOutbound(CompiledConfig config, String tag) {
  final servers = config.json['dns']['servers'] as List;
  Map server = _byTag(servers, tag);
  while (server['type'] == 'neko-dns-observed') {
    server = _byTag(servers, server['server'] as String);
  }
  return _byTag(
        config.json['outbounds'] as List,
        server['detour'] as String,
      )['outbound']
      as String;
}

void main() {
  for (final mode in OutboundMode.values) {
    for (final split in SplitMode.values) {
      test(
        '$mode / $split projects connection and DNS on the selected paths',
        () {
          final config = _compile(_fixture(mode, split));
          final route = config.json['route'] as Map;
          final dns = config.json['dns'] as Map;
          final outbounds = config.json['outbounds'] as List;
          final direct = split == SplitMode.direct;
          final rules = split == SplitMode.rule;
          final home = direct || mode == OutboundMode.proxy
              ? 'direct'
              : 'wireguard-path';
          final away = direct
              ? 'direct'
              : mode == OutboundMode.wireGuard
              ? 'wireguard-path'
              : config.proxyGroupTag;
          expect(route['final'], away);
          expect(_resolverOutbound(config, dns['final'] as String), away);
          final site = (route['rules'] as List).cast<Map>().where(
            (entry) => entry.containsKey('domain_suffix'),
          );
          expect(
            site.map((entry) => entry['outbound']),
            rules ? [home] : isEmpty,
          );
          final query = (dns['rules'] as List).cast<Map>();
          expect(query.length, rules ? 1 : 0);
          if (rules) {
            expect(
              _resolverOutbound(config, query.single['server'] as String),
              home,
            );
          }
          expect(
            outbounds.cast<Map>().where((item) => item['route'] == true),
            isEmpty,
          );
          if (direct) {
            expect(config.json['endpoints'], isNull);
          } else if (mode == OutboundMode.wireGuardProxy) {
            expect(_byTag(outbounds, 'node-hop')['detour'], 'wireguard-path');
            expect(
              _byTag(outbounds, 'wireguard-path')['block_uncovered'],
              isTrue,
            );
          }
        },
      );
    }
  }

  for (final topology in [
    OutboundMode.wireGuard,
    OutboundMode.wireGuardProxy,
  ]) {
    for (final mode in SplitMode.values) {
      test(
        'specific networks drive connection and DNS scopes in $topology / $mode',
        () {
          final snapshot = _fixture(topology, mode, allowed: '10.67.0.0/24')
            ..wireGuardNetworks = ['10.67.0.33/25'];
          snapshot.allNodes.single.outbound['server'] = 'second-hop.test';
          final config = _compile(snapshot);
          final route = config.json['route'] as Map;
          final dns = config.json['dns'] as Map;
          final outbounds = config.json['outbounds'] as List;
          final chain = topology == OutboundMode.wireGuardProxy;
          final active = mode != SplitMode.direct;
          final fallback = !active
              ? 'direct'
              : chain
              ? 'proxy'
              : 'wireguard-scoped';
          expect(route['final'], fallback);
          expect(
            ConfigCompiler.previewRouting(
              snapshot,
              target: CompileTarget.windows,
            ).finalOutbound,
            fallback,
          );
          expect(_resolverOutbound(config, dns['final'] as String), fallback);
          if (!active) {
            expect(config.json['endpoints'], isNull);
            return;
          }
          final scoped = _byTag(outbounds, 'wireguard-scoped');
          expect(scoped['scope'], ['10.67.0.0/25']);
          expect(scoped['allowed_ips'], ['10.67.0.0/24']);
          expect(scoped['fallback_outside_scope'], isTrue);
          final strict = _byTag(outbounds, 'wireguard-path');
          expect(strict['scope'], scoped['scope']);
          expect(strict['block_uncovered'], isTrue);
          expect(
            route['rules'],
            isNot(contains(containsPair('ip_cidr', ['10.67.0.0/24']))),
          );
          if (mode == SplitMode.rule) {
            final rule = (dns['rules'] as List).single as Map;
            expect(
              _resolverOutbound(config, rule['server'] as String),
              'wireguard-scoped',
            );
          }
          if (chain) {
            final node = _byTag(outbounds, 'node-hop');
            expect(node['detour'], 'wireguard-first-hop');
            expect(node['domain_resolver'], isNull);
            expect(
              _byTag(outbounds, 'wireguard-first-hop')['resolver'],
              'dns-wg-bootstrap',
            );
          }
        },
      );
    }
  }

  test('custom networks must be covered by peers with the corresponding interface family', () {
    final snapshot = _fixture(
      OutboundMode.wireGuardProxy,
      SplitMode.rule,
      allowed: '10.67.0.0/24',
    );
    for (final networks in <List<String>>[
      [],
      ['bad-domain.test'],
      ['10.67.0.0/23'],
      ['::/0'],
    ]) {
      snapshot.wireGuardNetworks = networks;
      expect(() => _compile(snapshot), throwsA(isA<ConfigCompileException>()));
    }
    expect(
      snapshot.wireGuardProfile!.parse().validateRoutingNetworks([
        '10.67.0.0/25',
        '10.67.0.100/32',
        '10.67.0.0/25',
      ]),
      ['10.67.0.0/25'],
    );
  });

  test('migration preserves the old strict global path and copies partial rules-mode networks', () {
    for (final mode in [SplitMode.rule, SplitMode.global, SplitMode.direct]) {
      final old =
          _fixture(
              OutboundMode.wireGuard,
              mode,
              allowed: '10.67.0.0/24',
            ).toJson()
            ..['version'] = 3
            ..['wireGuardSplit'] = true;
      old['settings']['autoConnect'] = true;
      final migrated = AppSnapshot.fromJson(old);
      expect(
        migrated.wireGuardNetworks,
        mode == SplitMode.global ? isNull : ['10.67.0.0/24'],
      );
      expect(migrated.settings.autoConnect, isFalse);
      expect(migrated.allNodes.single.id, 'hop');
      expect(migrated.toJson(), isNot(contains('wireGuardSplit')));
      expect(
        AppSnapshot.fromJson(migrated.toJson()).toJson(),
        migrated.toJson(),
      );
    }
  });

  test(
    'version four WireGuard-only state clears the invalid proxy auto mode',
    () {
      final old = _fixture(OutboundMode.wireGuard, SplitMode.rule).toJson()
        ..['version'] = 4;
      old['settings']['selectionMode'] = SelectionMode.auto.name;

      final migrated = AppSnapshot.fromJson(old);

      expect(migrated.outboundMode, OutboundMode.wireGuard);
      expect(migrated.settings.selectionMode, SelectionMode.manual);
      expect(migrated.toJson()['version'], AppSnapshot.formatVersion);
      expect(
        AppSnapshot.fromJson(migrated.toJson()).toJson(),
        migrated.toJson(),
      );
    },
  );

  test(
    'WireGuard-only compilation ignores a stale proxy auto-selection flag',
    () {
      final snapshot = _fixture(OutboundMode.wireGuard, SplitMode.rule)
        ..settings.selectionMode = SelectionMode.auto;

      final config = _compile(snapshot);

      expect(config.warnings, isNot(contains('自动选择没有候选节点，已暂时使用手动选择。')));
      expect(
        config.json['outbounds'],
        isNot(contains(containsPair('tag', 'auto'))),
      );
    },
  );

  test('DNS-only and mixed rules remain in independent projections of the same order', () {
    final snapshot = _fixture(OutboundMode.proxy, SplitMode.rule);
    snapshot.rules.insertAll(0, [
      RoutingRule(
        id: 'dns-only',
        name: 'DNS only',
        kind: RuleKind.domain,
        value: 'specific.example.cn',
        target: RuleTarget.proxy,
        scope: RuleScope.dns,
      ),
      RoutingRule(
        id: 'mixed',
        name: 'Mixed',
        kind: RuleKind.domainSuffix,
        value: 'example.cn',
        target: RuleTarget.block,
        logic: RuleLogic.and,
        conditions: const [
          RuleCondition(kind: RuleKind.domainSuffix, value: 'example.cn'),
          RuleCondition(kind: RuleKind.port, value: '443'),
        ],
      ),
    ]);
    final config = _compile(snapshot);
    expect(config.routeRuleNames.values, ['Mixed', '国内网站']);
    expect(
      (config.json['dns']['rules'] as List).cast<Map>().map(
        (item) => item['server'],
      ),
      ['dns-rule-1', 'dns-rule-3'],
    );
    expect(
      ConfigCompiler.previewRouting(
        snapshot,
        target: CompileTarget.windows,
      ).activeRuleIds,
      {'dns-only', 'mixed', 'domestic'},
    );
  });

  test(
    'a configured private WireGuard resolver must be covered by its scope',
    () {
      final snapshot = _fixture(OutboundMode.wireGuardProxy, SplitMode.rule)
        ..wireGuardNetworks = ['10.67.0.0/28'];
      expect(
        () => _compile(snapshot),
        throwsA(
          isA<ConfigCompileException>().having(
            (error) => error.message,
            'reason',
            contains('WireGuard 私网 DNS 10.67.0.53'),
          ),
        ),
      );
      snapshot.wireGuardNetworks = ['10.67.0.0/24'];
      expect(() => _compile(snapshot), returnsNormally);
    },
  );

  test(
    'version two migration preserves nodes and converts saved DNS rules once',
    () {
      final legacy =
          _fixture(OutboundMode.wireGuardProxy, SplitMode.rule).toJson()
            ..['version'] = 2
            ..['chainProxyEnabled'] = true;
      legacy['settings']['dns']['rules'] = [
        {'match': 'domain', 'value': 'legacy.test', 'target': 'direct'},
      ];
      final snapshot = AppSnapshot.fromJson(legacy);
      expect(snapshot.outboundMode, OutboundMode.wireGuardProxy);
      expect(snapshot.allNodes.single.id, 'hop');
      expect(snapshot.settings.autoConnect, isFalse);
      expect(snapshot.rules.first.scope, RuleScope.dns);
      expect(snapshot.toJson()['settings']['dns'], isNot(contains('rules')));
      expect(
        AppSnapshot.fromJson(snapshot.toJson()).toJson(),
        snapshot.toJson(),
      );
    },
  );

  final worker = Platform.environment['NEKO_ROUTING_TEST_WORKER'];
  if (worker != null) {
    test('generated configurations validate in the sing-box worker', () async {
      final directory = await Directory.systemTemp.createTemp(
        'neko-routing-test',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/config.json');
      for (final target in CompileTarget.values) {
        for (final topology in OutboundMode.values) {
          for (final split in SplitMode.values) {
            final scopes = <List<String>?>[
              null,
              if (topology != OutboundMode.proxy) ['10.67.0.0/24'],
            ];
            for (final scope in scopes) {
              final snapshot = _fixture(topology, split)
                ..wireGuardNetworks = scope;
              if (scope != null) {
                snapshot.allNodes.single.outbound['server'] = 'second-hop.test';
              }
              await file.writeAsString(
                _compile(snapshot, target: target).encoded,
              );
              final result = await Process.run(worker, [
                '-check',
                '-config',
                file.path,
              ]);
              expect(
                result.exitCode,
                0,
                reason:
                    '$target / $topology / $split / $scope: ${result.stderr}',
              );
            }
          }
        }
      }
    });
  }
}
