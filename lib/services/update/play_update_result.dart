// SPDX-License-Identifier: MIT
part of 'app_update_service.dart';

int? _code(StoreUpdate? play, PlayUpdateAction? playAction, int latestBuild) {
  return play != null &&
          (play.available || play.inProgress || playAction != null)
      ? (playAction == PlayUpdateAction.restart
            ? play.operation?.versionCode ?? play.versionCode
            : play.versionCode)
      : latestBuild;
}

String? _skipIdentity(PlayUpdateAction? playAction, StoreUpdate? play) {
  // The manifest can be ahead of Play's rollout. Skip the actual Play
  // offer, rather than hiding unrelated builds behind a manifest version.
  return playAction != null && play?.versionCode != null
      ? 'play_${play!.versionCode}'
      : null;
}
