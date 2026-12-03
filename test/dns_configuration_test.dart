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

  test('域名例外固定 DNS 出站，连接 IP 保留 TLS 主机名和备用上游', () {
    final value = snapshot();
    value.rules.insert(
      0,
      RoutingRule(
        id: 'dns-fixture',
        name: 'Internal DNS',
        kind: RuleKind.domainSuffix,
        value: 'example.com',
        target: RuleTarget.proxy,
        scope: RuleScope.dns,
        resolver: const RuleResolver(
          'https://resolver.example/custom',
          address: '2001:db8::54',
          backup: 'tcp://192.0.2.54',
        ),
      ),
    );
    final config = compile(value).json;
    final dns = config['dns'] as Map;
    final rules = (dns['rules'] as List).cast<Map>();
    expect(rules.first, containsPair('domain_suffix', ['example.com']));
    final servers = (dns['servers'] as List).cast<Map>();
    Map server(String tag) =>
        servers.singleWhere((entry) => entry['tag'] == tag);
    final observed = server(rules.first['server'] as String);
    expect(observed['rule_id'], 'dns-fixture');
    final selected = server(observed['server'] as String);
    expect(selected['fallback'], 'dns-policy-0-fallback');
    final endpoint = server(selected['server'] as String);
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
        'tag': endpoint['detour'],
        'outbound': 'proxy',
        'address': '2001:db8::54',
      },
    );
    expect(outbounds, isNot(contains(containsPair('route', true))));
  });
  test('废弃的出站模式使用直连，旧临时设置不会覆盖正式 DNS', () {
    expect(
      DnsSettings.fromJson({'upstreamRouting': 'legacy'}).toJson(),
      isNot(contains('upstreamRouting')),
    );
    final current = AppSettings.fromJson({
      'dns': {'directServer': 'http://legacy.example/dns-query'},
      'pendingDns': {'directServer': '192.0.2.53'},
      'previousDns': {'directServer': '192.0.2.54'},
    });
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
