import 'dart:convert';
import 'dart:io';

import 'package:cupo_x/core/cast/dlna_cast_service.dart';
import 'package:cupo_x/core/cloud/local_stream_proxy.dart';
import 'package:cupo_x/core/cloud/pan_resolver.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/sources/catvod_dart_fallback.dart';
import 'package:cupo_x/core/sources/lan_push_server.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/update/update_service.dart';
import 'package:cupo_x/core/utils/doh_resolver.dart';
import 'package:cupo_x/ui/pages/detail_page.dart';
import 'package:cupo_x/ui/widgets/poster_card.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('direct streams, domestic bypass and proxy agree on host boundaries', () {
    for (final entry in const {
      PanProvider.quark: ['quark.cn', 'cdn.quark.sm.cn'],
      PanProvider.uc: ['drive.uc.cn', 'ucweb.com'],
      PanProvider.baidu: ['d.pcs.baidu.com', 'bd.baidupcs.com', 'pan.baidu.com', 'yun.baidu.com'],
      PanProvider.cloud115: ['115.com', '115cdn.com', '115cdn.net', 'anxia.com'],
    }.entries) {
      for (final host in entry.value) {
        final url = 'https://${host.toUpperCase()}/movie.mkv';
        expect(PanProvider.detectProviderFromHost(url), entry.key);
        expect(DohResolver.isDomesticCloudDriveHost(host), isTrue);
        expect(SourceManager.isCloudDriveDirectStreamUrl(url), isTrue);
        expect(LocalStreamProxy.isCloud115Host(url), entry.key == PanProvider.cloud115);
        expect(
          LocalStreamProxy.isQuarkOrUcHost(url),
          [PanProvider.quark, PanProvider.uc].contains(entry.key),
        );
      }
    }
    for (final host in ['evilquark.cn', '115.com.invalid', 'api.github.com', 'www.baidu.com']) {
      expect(PanProvider.detectProviderFromHost(host), isNull);
      expect(SourceManager.isCloudDriveDirectStreamUrl('https://$host/v.mp4'), isFalse);
      expect(DohResolver.isDomesticCloudDriveHost(host), host == 'www.baidu.com');
    }
    expect(
      PanProvider.detectProviderFromHost('www.baidu.com', includeBroadDomesticSuffixes: true),
      PanProvider.baidu,
    );
    expect(LocalStreamProxy.isQuarkOrUcHost('/path/quark.cn'), isFalse);
    expect(SourceManager.isCloudDriveDirectStreamUrl('ftp://drive.uc.cn/file'), isFalse);
  });

  test('provider badges preserve single and mixed route priorities', () {
    for (final e in const {'quark': '夸克', 'uc': 'UC', 'baidu': '百度', 'cloud115': '115'}.entries) {
      final episode = PlayEpisode(name: 'Movie', url: '', panProvider: ' ${e.key.toUpperCase()} ');
      expect(DetailPage.formatEpisodeChipLabel(episode), startsWith('[${e.value}]'));
      expect(
        PosterCard.resolveSourceBadge(
          playSources: [
            PlaySource(name: '', episodes: [episode]),
          ],
        )?.text,
        '网盘 · ${e.value}',
      );
    }
    const mixed = PlaySource(name: '百度 115 uc 夸克');
    expect(DetailPage.detectPanProviderForSource(mixed), PanProvider.cloud115);
    expect(PosterCard.resolveSourceBadge(playSources: [mixed])?.text, '网盘 · 夸克 / UC / 115 / 百度');
  });

  test('LAN and DLNA exclude tunnel and cellular interfaces, keep physical hotel CGNAT', () {
    const hotel = '100.64.12.34';
    const virtual = [
      (interfaceName: 'Clash Meta TUN', address: '192.168.123.1'),
      (interfaceName: 'mihomo-tun0', address: '192.168.2.2'),
      (interfaceName: 'sing-box', address: '172.18.0.1'),
      (interfaceName: 'tailscale0', address: '100.100.1.2'),
      (interfaceName: 'zt0', address: '10.147.20.5'),
      (interfaceName: 'zerotier', address: '10.147.20.5'),
      (interfaceName: 'Wintun', address: '198.18.0.1'),
      (interfaceName: 'utun0', address: hotel),
      (interfaceName: 'pdp_ip0', address: hotel),
    ];
    for (final candidate in virtual) {
      expect(LanPushServer.selectBestLanIpv4([candidate]), '127.0.0.1');
      expect(DlnaCastService.buildLanUnicastTargets([candidate]), isEmpty);
    }
    for (final ip in ['10.0.0.8', hotel]) {
      final all = [...virtual, (interfaceName: 'en0', address: ip)];
      expect(LanPushServer.selectBestLanIpv4(all), ip);
      expect(DlnaCastService.selectBestLanIpv4ForTarget(all), ip);
      expect(DlnaCastService.buildLanUnicastTargets(all), hasLength(253));
    }
    final direct = DohResolver.filterPhysicalIpv4Interfaces([
      for (final name in ['pdp_ip0', 'wlan0', 'tailscale0', 'en0'])
        (name: name, address: InternetAddress(hotel)),
    ]);
    expect(direct.map((i) => i.name), ['en0', 'pdp_ip0', 'wlan0']);
  });

  test('SHA-256 bytes and streaming match published vectors across blocks', () {
    for (final vector in {
      '': 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      'abc': 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      'a' * 1000000: 'cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0',
    }.entries) {
      final bytes = utf8.encode(vector.key);
      final hex = CupoSha256(), raw = CupoSha256();
      for (var i = 0; i < bytes.length; i += 4093) {
        final chunk = bytes.sublist(i, (i + 4093).clamp(0, bytes.length));
        hex.add(chunk);
        raw.add(chunk);
      }
      expect(hex.closeHex(), vector.value);
      expect(CatVodCrypto.bytesToHex(raw.closeBytes()), vector.value);
      expect(CupoSha256.hashBytes(bytes), vector.value);
      expect(CatVodCrypto.bytesToHex(CupoSha256.digestBytes(bytes)), vector.value);
      expect(CatVodCrypto.sha256Hex(vector.key), vector.value);
      expect(CatVodCrypto.sha256Bytes(bytes), CupoSha256.digestBytes(bytes));
    }
    final mac = CatVodCrypto.hmacSha256Bytes(utf8.encode('Hi There'), List.filled(20, 0x0b));
    expect(
      CatVodCrypto.bytesToHex(mac),
      'b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7',
    );
  });
}
