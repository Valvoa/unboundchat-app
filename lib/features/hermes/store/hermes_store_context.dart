// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:uuid/uuid.dart';

import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import '../../../services/icon_classifier/conversation_icon_classifier.dart';
import '../../../services/icon_classifier/hermes_title_icons.dart';
import '../hermes_messenger.dart';
import 'hermes_e2e_gateway_registry.dart';

final Object _outboxReservationKey = Object();

/// Shared infrastructure for Hermes stores; domain state stays in the stores.
final class HermesStoreContext {
  HermesStoreContext(
    this.db, {
    HermesAccountAuthority? accountAuthority,
    String Function()? clientMessageIdGenerator,
    String Function()? promptAnswerIdGenerator,
    DateTime Function()? now,
    Timer Function(Duration, void Function())? timerFactory,
    this.reserveOutboxWake,
    ConversationIconClassifier? iconClassifier,
    bool Function()? iconOwnerIsCurrent,
  }) : _iconClassifier = iconClassifier ?? ConversationIconClassifier.shared,
       _iconOwnerIsCurrent = iconOwnerIsCurrent ?? (() => true),
       _iconWorkZone = Zone.current,
       accountAuthority = accountAuthority ?? HermesAccountAuthority(),
       clientMessageIdGenerator = clientMessageIdGenerator ?? const Uuid().v4,
       promptAnswerIdGenerator = promptAnswerIdGenerator ?? const Uuid().v4,
       now = now ?? DateTime.now,
       timerFactory = timerFactory ?? Timer.new;

  final AppDatabase db;
  final e2eGateways = HermesE2eGatewayRegistry();
  final HermesAccountAuthority accountAuthority;
  final String Function() clientMessageIdGenerator;
  final String Function() promptAnswerIdGenerator;
  final DateTime Function() now;
  final Timer Function(Duration, void Function()) timerFactory;
  final Future<void Function()> Function()? reserveOutboxWake;
  final ConversationIconClassifier _iconClassifier;
  final bool Function() _iconOwnerIsCurrent;
  final Zone _iconWorkZone;
  late final titleIcons = HermesTitleIcons(
    db,
    _iconClassifier,
    _iconWorkZone,
    () => !accountAuthority.terminal && _iconOwnerIsCurrent(),
  );

  Future<T> durableQueue<T>(Future<T> Function() action) {
    // Platforms without OS hand-off preserve synchronous admission ordering.
    if (reserveOutboxWake == null ||
        identical(Zone.current[_outboxReservationKey], this)) {
      return action();
    }
    return _withOutboxReservation(action);
  }

  Future<T> _withOutboxReservation<T>(Future<T> Function() action) async {
    final release = await reserveOutboxWake!();
    try {
      return await runZoned(action, zoneValues: {_outboxReservationKey: this});
    } finally {
      release();
    }
  }

  Future<Conversation> requireHermesConversation(
    int conversationId, {
    bool allowDeleted = false,
  }) async {
    final conversation = await (db.select(
      db.conversations,
    )..where((table) => table.id.equals(conversationId))).getSingleOrNull();
    if (conversation == null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.conversationNotFound,
      );
    }
    if (conversation.kind != ConversationKind.hermesRelay) {
      throw const HermesMessengerException(
        HermesMessengerFailure.conversationNotHermes,
      );
    }
    if (!allowDeleted && conversation.isDeleted) {
      throw const HermesMessengerException(
        HermesMessengerFailure.conversationDeleted,
      );
    }
    return conversation;
  }
}
