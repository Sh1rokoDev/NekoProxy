import 'package:flutter_test/flutter_test.dart';
import 'package:nekoproxy/domain/config_compiler.dart';
import 'package:nekoproxy/domain/dns_configuration.dart';
import 'package:nekoproxy/domain/models.dart';

void main() {
  AppSnapshot snapshot() => AppSnapshot.empty()
    ..subscriptions.add(
      Subscription(
        id: 'fixture',
        name: 'Fixture',
        nodes: [
          ProxyNode(
            id: 'a',
            name: 'A',
            tag: 'a',
            outbound: {
              'type': 'socks',
              'server': 'node.example',
              'server_port': 1080,
            },
          ),
        ],
      ),
    );

  CompiledConfig compile(AppSnapshot value) => ConfigCompiler.compile(
    value,
    target: CompileTarget.android,
    cachePath: 'cache.db',
    systemDnsServers: const ['2001:db8::53'],
  );

  test('分流模式与上游出站独立，规则按顺序选择服务器', () {
    final value = snapshot();
    final settings = value.settings.dnsOrDefault
      ..upstreamRouting = DnsUpstreamRouting.followRules
      ..rules = const [
        DnsRule(
          match: DnsMatch.domain,
          value: 'EXAMPLE.COM.',
          target: DnsTarget.proxy,
        ),
        DnsRule(
          match: DnsMatch.domainSuffix,
          value: 'example.com',
          target: DnsTarget.direct,
        ),
        DnsRule(
          match: DnsMatch.domainKeyword,
          value: 'INTERNAL',
          target: DnsTarget.custom,
          server: 'https://resolver.example/custom',
          address: '2001:db8::54',
          backup: 'tcp://192.0.2.54',
        ),
        DnsRule(
          match: DnsMatch.domainRegex,
          value: r'^dev[0-9]{1,2}\.example$',
          target: DnsTarget.direct,
        ),
        DnsRule(
          match: DnsMatch.domain,
          value: 'disabled.example',
          target: DnsTarget.proxy,
          enabled: false,
        ),
      ];
    final config = compile(value).json;
    final dns = config['dns'] as Map;
    final rules = (dns['rules'] as List).cast<Map>();
    expect(rules.take(4).map((rule) => rule.keys.first), [
      'domain',
      'domain_suffix',
      'domain_keyword',
      'domain_regex',
    ]);
    expect(rules[0]['domain'], ['example.com']);
    expect(rules[2]['server'], 'dns-rule-3');
    expect(rules[3]['domain_regex'], [r'^dev[0-9]{1,2}\.example$']);
    expect(rules.last['rule_set'], ['geosite-cn']);
    final servers = (dns['servers'] as List).cast<Map>();
    expect(
      servers.singleWhere((entry) => entry['tag'] == 'dns-rule-3')['server'],
      'dns-custom-1',
    );
    final custom = servers.singleWhere(
      (entry) => entry['tag'] == 'dns-custom-1',
    );
    expect(custom['fallback'], 'dns-custom-1-fallback');
    final endpoint = servers.singleWhere(
      (entry) => entry['tag'] == custom['server'],
    );
    expect(endpoint['path'], '/custom');
    expect(endpoint['tls'], {
      'enabled': true,
      'server_name': 'resolver.example',
    });
    final outbounds = (config['outbounds'] as List).cast<Map>();
    expect(
      outbounds.singleWhere((entry) => entry['tag'] == endpoint['detour']),
      {
        'type': dnsDialType,
        'tag': 'neko-dial-dns-custom-1',
        'route': true,
        'address': '2001:db8::54',
        'host': 'resolver.example',
      },
    );
    expect(
      outbounds.singleWhere(
        (entry) => entry['tag'] == 'node-a',
      )['domain_resolver']['server'],
      dnsUpstreamBootstrap,
    );
    final routeRules = config['route']['rules'] as List;
    expect(routeRules.first, containsPair('invert', true));

    settings.upstreamRouting = DnsUpstreamRouting.direct;
    final direct = compile(value).json;
    expect(direct['dns'], config['dns']);
    expect(
      (direct['outbounds'] as List).cast<Map>().singleWhere(
        (entry) => entry['tag'] == endpoint['detour'],
      )['outbound'],
      'direct',
    );

    for (final mode in [SplitMode.global, SplitMode.direct, SplitMode.rule]) {
      value.settings.splitMode = mode;
      settings.dnsRouting = mode != SplitMode.rule;
      final compiled = compile(value).json['dns'] as Map;
      expect(compiled['rules'], isEmpty);
      expect(
        compiled['final'],
        mode == SplitMode.direct ? 'dns-direct' : 'dns-proxy',
      );
    }
  });

  test('废弃的出站模式使用直连，旧临时设置不会覆盖正式 DNS', () {
    expect(
      DnsSettings.fromJson({'upstreamRouting': 'legacy'}).toJson(),
      containsPair('upstreamRouting', 'direct'),
    );
    final current = AppSettings.fromJson({
      'dns': {'directServer': 'http://legacy.example/dns-query'},
      'pendingDns': {'directServer': '192.0.2.53'},
      'previousDns': {'directServer': '192.0.2.54'},
    });
    expect(current.dnsOrDefault.upstreamRouting, DnsUpstreamRouting.direct);
    final encoded = current.toJson();
    expect(
      current.dnsOrDefault.directServer,
      'http://legacy.example/dns-query',
    );
    expect(encoded.containsKey('pendingDns'), isFalse);
    expect(encoded.containsKey('previousDns'), isFalse);
  });

  test('已保存的旧 HTTP DNS 地址仍通过 TLS 连接', () {
    const address = 'http://legacy.example:8443/custom';
    final value = snapshot()
      ..settings.dns = DnsSettings.fromJson({'directServer': address});
    expect(() => DnsEndpoint.parse(address), throwsFormatException);
    final servers = (compile(value).json['dns'] as Map)['servers'] as List;
    final transport = servers.cast<Map>().singleWhere(
      (server) => server['tag'] == 'dns-direct-transport',
    );
    expect(transport, containsPair('type', 'https'));
    expect(transport, containsPair('server_port', 8443));
    expect(transport, containsPair('path', '/custom'));
    expect(transport['tls'], {
      'enabled': true,
      'server_name': 'legacy.example',
    });
  });

  test('高级路由的 DNS 防递归保护不会修改原始规则', () {
    const route = {
      'rules': [
        {
          'inbound': ['tun-in'],
          'action': 'sniff',
        },
      ],
    };
    final value = snapshot()..advancedJson = const {'route': route};
    value.settings.dnsOrDefault.upstreamRouting =
        DnsUpstreamRouting.followRules;
    final first = compile(value);
    expect(
      first.json['route']['rules'].single,
      containsPair('type', 'logical'),
    );
    expect(value.advancedJson['route'], route);
    expect(compile(value).encoded, first.encoded);
  });

  test('非规则模式复用规范化域名，正则仅显示通用停用提示', () {
    const suffix = DnsRule(
      match: DnsMatch.domainSuffix,
      value: ' EXAMPLE.COM. ',
      target: DnsTarget.direct,
    );
    const regex = DnsRule(
      match: DnsMatch.domainRegex,
      value: r'(?P<first>other)\.example$',
      target: DnsTarget.direct,
    );
    expect(
      shouldWarnAboutInactiveDnsRules([suffix], 'WWW.EXAMPLE.COM.'),
      isTrue,
    );
    expect(shouldWarnAboutInactiveDnsRules([suffix], 'other.test'), isFalse);
    expect(shouldWarnAboutInactiveDnsRules([regex], 'other.test'), isTrue);
  });

  test('拒绝无法传递的端点字段及需递归解析的引导地址', () {
    for (final value in [
      'https://host.example/dns-query?token=x',
      'https://host.example:65536/dns-query',
      'udp://host.example/path',
      '999.1.1.1',
    ]) {
      expect(() => DnsEndpoint.parse(value), throwsFormatException);
    }
    expect(DnsEndpoint.parse('2001:db8::53').host, '2001:db8::53');
    expect(
      () => validateDnsEdit(
        DnsSettings(
          bootstrapServerOverride: 'https://resolver.example/dns-query',
        ),
        DnsSettings(),
      ),
      throwsFormatException,
    );
  });
}
