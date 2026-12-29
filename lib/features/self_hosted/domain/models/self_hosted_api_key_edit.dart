// SPDX-License-Identifier: MIT
enum SelfHostedApiKeyEditMode { keep, replace, remove }

class SelfHostedApiKeyEdit {
  final SelfHostedApiKeyEditMode mode;
  final String? replacement;
  final bool confirmReuseAcrossOrigins;

  const SelfHostedApiKeyEdit.keep({this.confirmReuseAcrossOrigins = false})
    : mode = SelfHostedApiKeyEditMode.keep,
      replacement = null;

  SelfHostedApiKeyEdit.replace(String apiKey)
    : mode = SelfHostedApiKeyEditMode.replace,
      replacement = apiKey,
      confirmReuseAcrossOrigins = false {
    if (apiKey.isEmpty) {
      throw ArgumentError.value(apiKey, 'apiKey');
    }
  }

  const SelfHostedApiKeyEdit.remove()
    : mode = SelfHostedApiKeyEditMode.remove,
      replacement = null,
      confirmReuseAcrossOrigins = false;
}
