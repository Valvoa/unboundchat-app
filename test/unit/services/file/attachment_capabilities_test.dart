// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/file/attachment_capabilities.dart';

void main() {
  test('the photo-limit copy names the per-message photo cap', () {
    expect(AttachmentCapabilities.maxImagesPerMessage, 4);
    final l10n = AppLocalizationsEn();
    for (final skipped in [1, 2]) {
      expect(
        l10n.photosPerMessageLimit(skipped),
        contains('${AttachmentCapabilities.maxImagesPerMessage} photos'),
      );
    }
    expect(l10n.photosPerMessageLimit(1), endsWith("1 photo wasn't added."));
    expect(l10n.photosPerMessageLimit(2), endsWith("2 photos weren't added."));
  });
}
