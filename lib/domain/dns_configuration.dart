import 'dart:io';

import 'models.dart';

const dnsInternalInbound = 'neko-dns-upstream';
const dnsNodeBootstrap = 'dns-node-bootstrap';
const dnsUpstreamBootstrap = 'dns-upstream-bootstrap';
const dnsDialType = 'neko-dns-dial';

class DnsEndpoint {
  const DnsEndpoint(this.type, this.host, this.port, this.path);

  final String type;
  final String host;
  final int? port;
  final String? path;

  bool get isLocal => type == 'local';
  bool get encrypted => const {'tls', 'https', 'quic', 'h3'}.contains(type);
  bool get needsResolution =>
      !isLocal && InternetAddress.tryParse(host) == null;

  factory DnsEndpoint.parse(String input, {bool upgradeSavedHttp = false}) {
    final value = input.trim();
    if (value.toLowerCase() == 'local') {
      return const DnsEndpoint('local', '', null, null);
    }
    final address = InternetAddress.tryParse(value);
    if (address != null && !value.contains('%')) {
      return DnsEndpoint('udp', address.address, null, null);
    }
    if (!value.contains('://')) {
      return DnsEndpoint('udp', dnsDomain(value), null, null);
    }
    final uri = Uri.tryParse(value);
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty) {
      throw const FormatException('DNS 地址须包含有效主机名或 IP');
    }
    // Older versions accepted http:// for DoH and opened a TLS connection.
    final type = upgradeSavedHttp && uri.scheme == 'http'
        ? 'https'
        : uri.scheme;
    if (!const {'udp', 'tcp', 'tls', 'https', 'quic', 'h3'}.contains(type)) {
      throw const FormatException('不支持该 DNS 协议');
    }
    if (uri.userInfo.isNotEmpty || uri.authority.contains('@')) {
      throw const FormatException('DNS 地址不支持用户信息');
    }
    if (uri.hasQuery || uri.hasFragment) {
      throw const FormatException('DNS 地址不支持查询参数或片段');
    }
    final port = uri.hasPort ? uri.port : null;
    if ((port != null && (port < 1 || port > 65535)) ||
        uri.authority.endsWith(':')) {
      throw const FormatException('DNS 端口须在 1 到 65535 之间');
    }
    final hasPath = type == 'https' || type == 'h3';
    if (!hasPath && uri.path.isNotEmpty) {
      throw const FormatException('该 DNS 协议不支持 URL 路径');
    }
    final ip = InternetAddress.tryParse(uri.host);
    final host = ip != null && !uri.host.contains('%')
        ? ip.address
        : dnsDomain(uri.host);
    if (ip == null && RegExp(r'^\d+(\.\d+){3}$').hasMatch(host)) {
      throw const FormatException('DNS 地址包含无效的 IPv4 地址');
    }
    return DnsEndpoint(
      type,
      host,
      port,
      hasPath ? (uri.path.isEmpty ? '/dns-query' : uri.path) : null,
    );
  }

  Map<String, dynamic> config(String tag, String detour) => {
    'tag': tag,
    'type': type,
    if (!isLocal) 'server': host,
    if (port != null) 'server_port': port,
    if (path != null) 'path': path,
    'detour': detour,
    if (encrypted)
      'tls': {'enabled': true, if (needsResolution) 'server_name': host},
  };
}

String dnsDomain(String value) {
  final lower = value.trim().toLowerCase();
  final host = lower.endsWith('.')
      ? lower.substring(0, lower.length - 1)
      : lower;
  if (host.length > 253 ||
      !host
          .split('.')
          .every(RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$').hasMatch) ||
      (RegExp(r'^\d+(\.\d+){3}$').hasMatch(host) &&
          InternetAddress.tryParse(host) == null)) {
    throw const FormatException('请填写有效域名，国际化域名可使用 Punycode');
  }
  return host;
}

String dnsPinnedAddress(String value) {
  final input = value.trim();
  if (input.isEmpty) return '';
  final address = InternetAddress.tryParse(input);
  if (address == null || input.contains('%')) {
    throw const FormatException('连接 IP 须为 IPv4 或 IPv6 地址');
  }
  return address.address;
}

({String key, String value}) dnsRuleCondition(DnsRule rule) {
  final value = rule.value.trim();
  if (value.isEmpty) throw const FormatException('域名规则的匹配值不能为空');
  return switch (rule.match) {
    DnsMatch.domain => (key: 'domain', value: dnsDomain(value)),
    DnsMatch.domainSuffix => (key: 'domain_suffix', value: dnsDomain(value)),
    DnsMatch.domainKeyword => (
      key: 'domain_keyword',
      value: value.toLowerCase(),
    ),
    DnsMatch.domainRegex => (key: 'domain_regex', value: rule.value),
  };
}

/// Whether a query result should mention that configured DNS rules are off.
bool shouldWarnAboutInactiveDnsRules(List<DnsRule> rules, String host) {
  final domain = dnsDomain(host);
  for (final rule in rules) {
    if (!rule.enabled) continue;
    try {
      final condition = dnsRuleCondition(rule);
      final value = condition.value;
      final matches = switch (rule.match) {
        DnsMatch.domain => domain == value,
        DnsMatch.domainSuffix => domain == value || domain.endsWith('.$value'),
        DnsMatch.domainKeyword => domain.contains(value),
        // Report the general warning without evaluating a Go pattern in Dart.
        DnsMatch.domainRegex => true,
      };
      if (matches) return true;
    } on FormatException {
      // Skip malformed conditions from older settings.
      continue;
    }
  }
  return false;
}

void validateDnsEdit(DnsSettings settings, DnsSettings previous) {
  void verifyBackup(String value, {bool bootstrap = false}) {
    if (value.isEmpty) return;
    final endpoint = DnsEndpoint.parse(value);
    if (endpoint.isLocal || (bootstrap && endpoint.needsResolution)) {
      throw const FormatException('备用 DNS 须有明确上游，引导的备用 DNS 须使用 IP 地址');
    }
  }

  verifyBackup(settings.bootstrapBackup, bootstrap: true);
  verifyBackup(settings.nodeBootstrapBackup, bootstrap: true);
  verifyBackup(settings.directBackup);
  verifyBackup(settings.proxyBackup);
  void verify(String text, String pin, String oldText, String oldPin) {
    if (text == oldText && pin == oldPin) return;
    if (text.trim().toLowerCase() == 'fakeip') {
      throw const FormatException('DNS 地址不能使用 FakeIP');
    }
    final endpoint = DnsEndpoint.parse(text);
    if (dnsPinnedAddress(pin).isNotEmpty && !endpoint.needsResolution) {
      throw const FormatException('连接 IP 仅用于域名形式的 DNS');
    }
  }

  verify(
    settings.directServer,
    settings.directAddress,
    previous.directServer,
    previous.directAddress,
  );
  verify(
    settings.proxyServer,
    settings.proxyAddress,
    previous.proxyServer,
    previous.proxyAddress,
  );
  for (final (endpoint, pin) in [
    (settings.bootstrapServerOverride, settings.bootstrapAddress),
    (settings.nodeBootstrapServer, settings.nodeBootstrapAddress),
  ]) {
    final address = dnsPinnedAddress(pin);
    if (endpoint.isEmpty && address.isEmpty) continue;
    final parsed = DnsEndpoint.parse(endpoint);
    if (parsed.isLocal || parsed.needsResolution != address.isNotEmpty) {
      throw const FormatException('引导 DNS 须使用 IP，或同时填写主机名和连接 IP');
    }
  }
  for (final (index, rule) in settings.rules.indexed) {
    try {
      dnsRuleCondition(rule);
      if (rule.target != DnsTarget.custom) continue;
      final endpoint = DnsEndpoint.parse(rule.server);
      verifyBackup(rule.backup);
      if (endpoint.isLocal ||
          (dnsPinnedAddress(rule.address).isNotEmpty &&
              !endpoint.needsResolution)) {
        throw const FormatException('自定义 DNS 须有明确上游，连接 IP 仅用于域名形式的地址');
      }
    } on FormatException catch (error) {
      throw FormatException('第 ${index + 1} 条 DNS 规则：${error.message}');
    }
  }
  if (settings.timeout != previous.timeout &&
      (!RegExp(r'^[0-9]+(?:\.[0-9]+)?(?:ms|s|m)$').hasMatch(settings.timeout) ||
          double.parse(
                RegExp(r'^\d+(?:\.\d+)?').stringMatch(settings.timeout)!,
              ) <=
              0)) {
    throw const FormatException('单次查询超时须为有效时长，例如 10s');
  }
}
