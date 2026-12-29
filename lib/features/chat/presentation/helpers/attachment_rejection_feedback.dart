// SPDX-License-Identifier: MIT
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../services/file/file_picker_service.dart';

const _bytesPerMiB = 1024 * 1024;

/// One notice line naming a file the chat refused and why.
String attachmentRejectionLine(
  AppLocalizations l10n,
  AttachmentRejection rejection,
) => switch (rejection.reason) {
  AttachmentRejectionReason.tooLarge => l10n.attachmentRejectedTooLarge(
    rejection.name,
    (rejection.maxBytes ?? 0) ~/ _bytesPerMiB,
  ),
  AttachmentRejectionReason.unsupportedType =>
    l10n.attachmentRejectedUnsupportedType(rejection.name),
};
