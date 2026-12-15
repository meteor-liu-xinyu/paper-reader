import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/core/join_qr.dart';
import 'package:paper_reader/sync/group_host.dart';

void main() {
  group('扫码加入载荷', () {
    test('编解码往返：保留地址、邀请码与中文组名', () {
      const payload = JoinQrPayload(
        baseUrl: 'http://192.168.1.5:8787',
        code: 'AB23CD',
        groupName: '多模态论文精读',
      );
      final text = payload.encode();
      expect(text, startsWith(kJoinQrPrefix));

      final parsed = JoinQrPayload.tryParse(text);
      expect(parsed, isNotNull);
      expect(parsed!.baseUrl, 'http://192.168.1.5:8787');
      expect(parsed.code, 'AB23CD');
      expect(parsed.groupName, '多模态论文精读');
    });

    test('缺端口补默认 8787，尾斜杠被归一化', () {
      const payload =
          JoinQrPayload(baseUrl: 'http://10.0.0.8:8787/', code: 'ABC123');
      final parsed = JoinQrPayload.tryParse(payload.encode());
      expect(parsed!.baseUrl, 'http://10.0.0.8:8787');
    });

    test('小写邀请码被规范成大写', () {
      final text = _encodeRaw(
          {'u': 'http://192.168.1.5', 'c': 'ab23cd', 'n': ''});
      final parsed = JoinQrPayload.tryParse(text);
      expect(parsed, isNotNull);
      expect(parsed!.code, 'AB23CD');
      expect(parsed.baseUrl, 'http://192.168.1.5:8787');
    });

    test('拒绝非本应用的二维码与损坏载荷', () {
      expect(JoinQrPayload.tryParse('https://example.com'), isNull);
      expect(JoinQrPayload.tryParse(''), isNull);
      expect(JoinQrPayload.tryParse(kJoinQrPrefix), isNull);
      expect(JoinQrPayload.tryParse('$kJoinQrPrefix!!!!'), isNull);
      // JSON 合法但字段不完整（邀请码太短）
      expect(
        JoinQrPayload.tryParse(_encodeRaw({'u': 'http://a', 'c': 'ABC'})),
        isNull,
      );
    });

    test('拒绝非法协议、缺地址或非法邀请码', () {
      expect(
        JoinQrPayload.tryParse(
            _encodeRaw({'u': 'ftp://192.168.1.5', 'c': 'ABC123'})),
        isNull,
      );
      expect(JoinQrPayload.tryParse(_encodeRaw({'c': 'ABC123'})), isNull);
      expect(
        JoinQrPayload.tryParse(
            _encodeRaw({'u': 'http://192.168.1.5', 'c': 'A1'})),
        isNull,
      );
      expect(
        JoinQrPayload.tryParse(
            _encodeRaw({'u': 'http://192.168.1.5', 'c': 'ABC 123'})),
        isNull,
      );
    });

    test('超长文本不当成本应用的码', () {
      expect(JoinQrPayload.tryParse('$kJoinQrPrefix${'A' * 2000}'), isNull);
    });
  });

  group('主机地址选择（多网卡）', () {
    test('Hyper-V 虚拟网卡排在 WLAN 前面时，选 WLAN 而不是 172.x', () {
      final picked = GroupHost.pickLanIpv4([
        (name: 'vEthernet (Default Switch)', addresses: ['172.25.208.1']),
        (name: 'WLAN', addresses: ['192.168.43.44']),
      ]);
      expect(picked, '192.168.43.44');
    });

    test('只有虚拟网卡时仍兜底返回，避免界面没有地址', () {
      final picked = GroupHost.pickLanIpv4([
        (name: 'vEthernet (Default Switch)', addresses: ['172.25.208.1']),
      ]);
      expect(picked, '172.25.208.1');
    });

    test('跳过链路本地地址；Wi-Fi 优先于有线', () {
      final picked = GroupHost.pickLanIpv4([
        (name: 'Ethernet', addresses: ['169.254.10.2', '10.0.0.8']),
        (name: 'WLAN', addresses: ['169.254.20.3', '192.168.43.44']),
      ]);
      expect(picked, '192.168.43.44');
    });

    test('Android 网卡名：wlan0 优先于 rmnet 移动数据', () {
      final picked = GroupHost.pickLanIpv4([
        (name: 'rmnet_data0', addresses: ['10.82.13.7']),
        (name: 'wlan0', addresses: ['192.168.1.23']),
      ]);
      expect(picked, '192.168.1.23');
    });

    test('Tailscale 地址优先（手机跨网也能连），即使 WLAN 也可用', () {
      final picked = GroupHost.pickLanIpv4([
        (name: 'vEthernet (Default Switch)', addresses: ['172.25.208.1']),
        (name: 'WLAN', addresses: ['10.7.196.157']),
        (name: 'Tailscale', addresses: ['100.113.83.5']),
      ]);
      expect(picked, '100.113.83.5');
    });

    test('没有 Tailscale 时仍回到 WLAN，不被虚拟网卡抢走', () {
      final picked = GroupHost.pickLanIpv4([
        (name: 'vEthernet (Default Switch)', addresses: ['172.25.208.1']),
        (name: 'WLAN', addresses: ['10.7.196.157']),
      ]);
      expect(picked, '10.7.196.157');
    });
  });
}

/// 测试辅助：直接生成「前缀 + base64url(JSON)」，用来构造异常的原始载荷。
String _encodeRaw(Map<String, Object?> json) {
  final body =
      base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
  return '$kJoinQrPrefix$body';
}
