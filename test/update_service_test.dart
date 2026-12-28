import 'package:flutter_test/flutter_test.dart';
import 'package:xuncode/services/update_service.dart';

GithubRelease _release(List<Map<String, String>> assets, {String tag = 'v2.0.0'}) {
  return GithubRelease(
    tagName: tag,
    name: tag,
    body: '',
    htmlUrl: 'https://github.com/H4F8/XunCode/releases/tag/$tag',
    prerelease: false,
    assets: assets
        .map((a) => ReleaseAsset(name: a['name']!, downloadUrl: a['url']!))
        .toList(),
    versionParts: UpdateService.parseVersion(tag),
  );
}

void main() {
  group('GithubRelease.apkAsset', () {
    test('prefers nonroot apk and ignores non-apk files', () {
      final r = _release([
        {'name': 'xuncode-2.0.0-root-release.apk', 'url': 'https://x/root.apk'},
        {'name': 'xuncode-2.0.0-nonroot-release.apk', 'url': 'https://x/nonroot.apk'},
        {'name': 'app-release.apk.sha256', 'url': 'https://x/apk.sha256'},
        {'name': 'source.tar.gz', 'url': 'https://x/src.tar.gz'},
      ]);
      expect(r.apkAsset?.downloadUrl, 'https://x/nonroot.apk');
      expect(r.downloadUrlFor(InstallPlatform.github), 'https://x/nonroot.apk');
    });

    test('falls back to any apk then release page', () {
      final anyApk = _release([
        {'name': 'xuncode-release.apk', 'url': 'https://x/any.apk'},
      ]);
      expect(anyApk.apkAsset?.downloadUrl, 'https://x/any.apk');
      final none = _release([
        {'name': 'xuncode.deb', 'url': 'https://x/deb'},
      ]);
      expect(none.apkAsset, isNull);
      expect(none.downloadUrlFor(InstallPlatform.github), none.htmlUrl);
    });

    test('rustore always points to the release page', () {
      final r = _release([
        {'name': 'xuncode-nonroot-release.apk', 'url': 'https://x/nonroot.apk'},
      ]);
      expect(r.downloadUrlFor(InstallPlatform.rustore), r.htmlUrl);
    });
  });

  test('apkFileName sanitises tag', () {
    expect(UpdateService.apkFileName('v2.0.0'), 'xuncode-v2.0.0.apk');
    expect(UpdateService.apkFileName('v2/0 beta'), 'xuncode-v2_0_beta.apk');
    expect(UpdateService.apkFileName(''), 'xuncode-update.apk');
  });
}
