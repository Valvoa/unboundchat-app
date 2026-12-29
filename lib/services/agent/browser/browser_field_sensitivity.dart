import '../../../features/agent/domain/agent_browser_session.dart';

/// Classifies a live form field from engine-reported signals only
/// (never from field values). Used by the InAppWebView engine so the
/// same rules are unit-testable without a platform WebView.
BrowserFormFieldSensitivity classifyBrowserFormField({
  String? inputType,
  String? name,
  String? autocomplete,
  String? label,
}) {
  final type = _normalize(inputType);
  // Autocomplete tokens are matched verbatim (hyphens intact) because the
  // HTML spec defines them with hyphens; free-text signals are normalized.
  final auto = (autocomplete ?? '').toLowerCase().trim();
  final haystack = [
    _normalize(name),
    _normalize(autocomplete),
    _normalize(label),
  ].join(' ');

  if (type == 'password' ||
      auto == 'current-password' ||
      auto == 'new-password' ||
      _matchesAny(haystack, _credentialTerms)) {
    return BrowserFormFieldSensitivity.credential;
  }
  if (auto.startsWith('cc-') || _matchesAny(haystack, _paymentTerms)) {
    return BrowserFormFieldSensitivity.payment;
  }
  if (auto == 'one-time-code' || _matchesAny(haystack, _oneTimeCodeTerms)) {
    return BrowserFormFieldSensitivity.oneTimeCode;
  }
  if (_matchesAny(haystack, _governmentIdTerms)) {
    return BrowserFormFieldSensitivity.governmentId;
  }
  if (type == 'email' ||
      type == 'tel' ||
      _personalAutocomplete.contains(auto) ||
      _matchesAny(haystack, _personalTerms)) {
    return BrowserFormFieldSensitivity.personal;
  }
  if (type == 'hidden') return BrowserFormFieldSensitivity.unknown;
  return BrowserFormFieldSensitivity.safe;
}

const _credentialTerms = ['password', 'passwd', 'passphrase', 'pwd'];

const _paymentTerms = [
  'card number',
  'cardnumber',
  'card_number',
  'credit card',
  'creditcard',
  'cvv',
  'cvc',
  'card verification',
  'expiry',
  'iban',
  'account number',
  'routing number',
];

const _oneTimeCodeTerms = [
  'one-time',
  'one time code',
  'otp',
  'totp',
  '2fa',
  'mfa',
  'verification code',
  'security code',
  'auth code',
];

const _governmentIdTerms = [
  'ssn',
  'social security',
  'passport',
  'national id',
  'nationalid',
  'tax id',
  'taxpayer',
  'driver license',
  'drivers license',
  'personal identification number',
  'oib',
];

const _personalTerms = [
  'email',
  'e-mail',
  'phone',
  'telephone',
  'mobile',
  'first name',
  'firstname',
  'last name',
  'lastname',
  'full name',
  'fullname',
  'address',
  'street',
  'postal',
  'zip code',
  'zipcode',
  'city',
  'birth',
  'dob',
];

const _personalAutocomplete = {
  'email',
  'tel',
  'tel-national',
  'name',
  'given-name',
  'additional-name',
  'family-name',
  'honorific-prefix',
  'honorific-suffix',
  'nickname',
  'street-address',
  'address-line1',
  'address-line2',
  'address-line3',
  'address-level1',
  'address-level2',
  'address-level3',
  'address-level4',
  'country',
  'country-name',
  'postal-code',
  'bday',
  'bday-day',
  'bday-month',
  'bday-year',
  'sex',
  'organization',
};

String _normalize(String? value) {
  if (value == null) return '';
  return value
      .toLowerCase()
      .replaceAll(RegExp(r'[_\-\.]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

bool _matchesAny(String haystack, List<String> terms) {
  if (haystack.isEmpty) return false;
  for (final term in terms) {
    final normalizedTerm = _normalize(term);
    if (normalizedTerm.isEmpty) continue;
    if (haystack.contains(normalizedTerm)) return true;
  }
  return false;
}
