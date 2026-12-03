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

  test(
    'limited WireGuard applies network rules and uses a physical fallback',
    () {
      final snapshot = _fixture(
        OutboundMode.wireGuard,
        SplitMode.rule,
        allowed: '10.67.0.0/24',
      )..wireGuardSplit = true;
      final config = _compile(snapshot);
      expect(config.json['route']['final'], 'direct');
      expect(
        config.json['route']['rules'],
        contains(containsPair('ip_cidr', ['10.67.0.0/24'])),
      );
      expect(
        _resolverOutbound(config, config.json['dns']['final'] as String),
        'direct',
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
            final snapshot = _fixture(topology, split);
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
              reason: '$target / $topology / $split: ${result.stderr}',
            );
          }
        }
      }
    });
  }
}
