// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:googleapis/calendar/v3.dart' as google_calendar;
import 'package:http/http.dart' as http;

import '../../../../core/database/database.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../agent/domain/agent_calendar_event_draft.dart';
import '../../domain/google_connector_scope_registry.dart';
import '../../domain/models/connector_models.dart';
import '../repositories/connector_metadata_repository.dart';
import 'google_connector_auth_models.dart';
import 'google_connector_calendar_read_client.dart';
import 'google_connector_client_factory.dart';

final googleCalendarWriteClientProvider = Provider<CalendarWriteClient>((ref) {
  return GoogleCalendarWriteClient(
    clientFactory: ref.watch(googleConnectorClientFactoryProvider),
    metadataRepository: ref.watch(connectorMetadataRepositoryProvider),
  );
});

abstract interface class CalendarWriteClient {
  Future<CalendarWriteValidationResult> validateCreate(
    CalendarEventCreateRequest request,
  );

  Future<CalendarWriteResult> createEvent(
    CalendarEventCreateRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  });

  Future<CalendarWriteValidationResult> validateUpdate(
    CalendarEventUpdateRequest request,
  );

  Future<CalendarWriteResult> updateEvent(
    CalendarEventUpdateRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  });

  Future<CalendarWriteValidationResult> validateDelete(
    CalendarEventDeleteRequest request,
  );

  Future<CalendarWriteResult> deleteEvent(
    CalendarEventDeleteRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  });
}

class GoogleCalendarWriteClient implements CalendarWriteClient {
  const GoogleCalendarWriteClient({
    required GoogleConnectorClientFactory clientFactory,
    required ConnectorMetadataRepository metadataRepository,
  }) : _clientFactory = clientFactory,
       _metadataRepository = metadataRepository;

  static const _calendarListFields = 'items(id,primary,timeZone),nextPageToken';
  static const _eventFields =
      'id,etag,status,summary,location,start,end,updated,visibility,'
      'attendees(responseStatus),attendeesOmitted';

  final GoogleConnectorClientFactory _clientFactory;
  final ConnectorMetadataRepository _metadataRepository;

  @override
  Future<CalendarWriteValidationResult> validateCreate(
    CalendarEventCreateRequest request,
  ) async {
    final account = await _loadWritableCalendarAccount(
      request.accountId,
      expectedAccountRef: request.accountRef,
    );
    if (!account.ok) return account.toValidationResult();
    if (!hasRequiredGoogleConnectorScopes(
      grantedScopes: _decodeScopes(account.account!.grantedScopesJson),
      operation: GoogleConnectorOperation.calendarListRead,
    )) {
      return CalendarWriteValidationResult.failed(
        CalendarWriteErrorType.scopeMissing,
        affectedAccountRef: account.account!.accountUuid,
        missingOperation: GoogleConnectorOperation.calendarListRead,
      );
    }
    final draft = request.draft.normalizedForSave();
    if (!_validWritableDraft(draft)) {
      return const CalendarWriteValidationResult.failed(
        CalendarWriteErrorType.invalidPayload,
      );
    }
    return CalendarWriteValidationResult.ok(account: account.account);
  }

  @override
  Future<CalendarWriteResult> createEvent(
    CalendarEventCreateRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    if (isCancelled?.call() ?? false) {
      return CalendarWriteResult._refused(
        CalendarWriteErrorType.transientNetwork,
      );
    }
    final validation = await validateCreate(request);
    if (!validation.ok) {
      return CalendarWriteResult._refused(
        validation.errorType!,
        affectedAccountRef: request.accountRef ?? validation.affectedAccountRef,
        missingOperation: validation.missingOperation,
      );
    }

    final account = validation.account!;
    final accountRef = account.accountUuid;
    GoogleConnectorAuthorizedApi<google_calendar.CalendarApi>? authorized;
    var mutationDispatched = false;
    try {
      authorized = await _clientFactory.calendarApi(
        operations: const [
          GoogleConnectorOperation.calendarEventsWrite,
          GoogleConnectorOperation.calendarListRead,
        ],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: account.providerAccountIdHash,
        knownGrantedScopes: _decodeScopes(account.grantedScopesJson),
        account: (repository: _metadataRepository, accountUuid: accountRef),
      );
      if (isCancelled?.call() ?? false) {
        return CalendarWriteResult._refused(
          CalendarWriteErrorType.transientNetwork,
        );
      }
      final calendar = await _writableCalendar(
        authorized.api,
        request.calendarIdAlias,
      );
      if (calendar == null) {
        return CalendarWriteResult._refused(
          CalendarWriteErrorType.invalidTarget,
        );
      }
      if (isCancelled?.call() ?? false) {
        return CalendarWriteResult._refused(
          CalendarWriteErrorType.transientNetwork,
        );
      }
      final draft = request.draft.normalizedForSave();
      final idempotencyKey = request.idempotencyKey;
      final eventId = idempotencyKey == null
          ? null
          : _idempotentEventId(idempotencyKey);
      mutationDispatched = true;
      google_calendar.Event created;
      try {
        created = await abortGoogleConnectorOperationOnCancellation(
          operation: authorized.api.events.insert(
            _apiEventFromDraft(draft)..id = eventId,
            calendar.providerCalendarId,
            sendUpdates: 'none',
            $fields: _eventFields,
          ),
          cancellationSignal: cancellationSignal,
          abort: authorized.close,
        );
      } on google_calendar.DetailedApiRequestError catch (error) {
        if (eventId == null || error.status != 409) rethrow;
        // The id is derived from the approved operation, so a 409 means an
        // earlier attempt whose answer was lost already created this event.
        final existing = await _eventFromEarlierAttempt(
          authorized,
          providerCalendarId: calendar.providerCalendarId,
          eventId: eventId,
          cancellationSignal: cancellationSignal,
        );
        if (existing == null) {
          return CalendarWriteResult.failed(
            CalendarWriteErrorType.conflict,
            affectedAccountRef: accountRef,
          );
        }
        created = existing;
      }
      final metadata = googleCalendarEventMetadataFromApi(
        calendar: calendar,
        event: created,
      );
      if (metadata == null) {
        return CalendarWriteResult.failed(CalendarWriteErrorType.providerError);
      }
      final item = await _upsertEvent(account: account, metadata: metadata);
      return CalendarWriteResult.ok({
        'status': 'executed',
        'action_type': 'calendar_create',
        'provider': ConnectorProviderType.googleCalendar.storageValue,
        'account_id': account.id,
        'event_item_uuid': item.itemUuid,
        'calendar_id_alias': metadata.calendarIdAlias,
        'attendee_count': draft.attendeeCount,
        if (draft.durationMinutes != null)
          'duration_minutes': draft.durationMinutes,
      });
    } catch (error) {
      return _writeFailure(
        error,
        accountRef: accountRef,
        mutationDispatched: mutationDispatched,
      );
    } finally {
      authorized?.close();
    }
  }

  @override
  Future<CalendarWriteValidationResult> validateUpdate(
    CalendarEventUpdateRequest request,
  ) async {
    final event = await _loadWritableCalendarEvent(
      accountId: request.accountId,
      expectedAccountRef: request.accountRef,
      eventItemUuid: request.eventItemUuid,
    );
    if (!event.ok) return event.toValidationResult();
    if (!_validEtag(request.reviewedEtag) ||
        request.reviewedEtag != event.item!.versionToken) {
      return const CalendarWriteValidationResult.failed(
        CalendarWriteErrorType.conflict,
      );
    }
    final draft = request.draft.normalizedForSave();
    if (!_validWritableDraft(draft)) {
      return const CalendarWriteValidationResult.failed(
        CalendarWriteErrorType.invalidPayload,
      );
    }
    final requestedAlias = normalizeGoogleCalendarAlias(
      draft.calendarTargetAlias,
    );
    final currentAlias = _calendarAliasFromItem(event.item!);
    if (requestedAlias != null &&
        currentAlias != null &&
        requestedAlias != currentAlias) {
      return const CalendarWriteValidationResult.failed(
        CalendarWriteErrorType.invalidPayload,
      );
    }
    return CalendarWriteValidationResult.ok(
      account: event.account,
      item: event.item,
    );
  }

  @override
  Future<CalendarWriteResult> updateEvent(
    CalendarEventUpdateRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    if (isCancelled?.call() ?? false) {
      return CalendarWriteResult._refused(
        CalendarWriteErrorType.transientNetwork,
      );
    }
    final validation = await validateUpdate(request);
    if (!validation.ok) {
      return CalendarWriteResult._refused(
        validation.errorType!,
        affectedAccountRef: request.accountRef ?? validation.affectedAccountRef,
        missingOperation: validation.missingOperation,
      );
    }

    final account = validation.account!;
    final accountRef = account.accountUuid;
    GoogleConnectorAuthorizedApi<google_calendar.CalendarApi>? authorized;
    var mutationDispatched = false;
    try {
      final item = validation.item!;
      authorized = await _clientFactory.calendarApi(
        operations: const [GoogleConnectorOperation.calendarEventsWrite],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: account.providerAccountIdHash,
        knownGrantedScopes: _decodeScopes(account.grantedScopesJson),
      );
      if (isCancelled?.call() ?? false) {
        return CalendarWriteResult._refused(
          CalendarWriteErrorType.transientNetwork,
        );
      }
      final calendar = _summaryFromItem(item);
      // Read the complete resource so PUT preserves properties outside the
      // reviewed draft, including reminders, visibility and attendee responses.
      final current = await abortGoogleConnectorOperationOnCancellation(
        operation: authorized.api.events.get(
          calendar.providerCalendarId,
          item.providerItemId!,
        ),
        cancellationSignal: cancellationSignal,
        abort: authorized.close,
      );
      if (isCancelled?.call() ?? false) {
        return CalendarWriteResult._refused(
          CalendarWriteErrorType.transientNetwork,
        );
      }
      final managed = _apiEventFromDraft(request.draft.normalizedForSave());
      final attendeesByEmail = {
        for (final attendee
            in current.attendees ?? <google_calendar.EventAttendee>[])
          if (attendee.email != null) attendee.email!.toLowerCase(): attendee,
      };
      current
        ..summary = managed.summary
        ..description = managed.description
        ..location = managed.location
        ..start = managed.start
        ..end = managed.end
        ..attendees = [
          for (final attendee
              in managed.attendees ?? <google_calendar.EventAttendee>[])
            attendeesByEmail[attendee.email?.toLowerCase()] ?? attendee,
        ];
      mutationDispatched = true;
      final updated = await abortGoogleConnectorOperationOnCancellation(
        operation:
            google_calendar.CalendarApi(
              _CalendarConditionalClient(
                authorized.session.client,
                request.reviewedEtag!,
              ),
            ).events.update(
              current,
              calendar.providerCalendarId,
              item.providerItemId!,
              sendUpdates: 'none',
              supportsAttachments: true,
              conferenceDataVersion: 1,
              $fields: _eventFields,
            ),
        cancellationSignal: cancellationSignal,
        abort: authorized.close,
      );
      final metadata = googleCalendarEventMetadataFromApi(
        calendar: calendar,
        event: updated,
      );
      if (metadata == null) {
        return CalendarWriteResult.failed(CalendarWriteErrorType.providerError);
      }
      final updatedItem = await _upsertEvent(
        account: account,
        metadata: metadata,
        itemUuid: item.itemUuid,
      );
      final draft = request.draft.normalizedForSave();
      return CalendarWriteResult.ok({
        'status': 'executed',
        'action_type': 'calendar_update',
        'provider': ConnectorProviderType.googleCalendar.storageValue,
        'account_id': account.id,
        'event_item_uuid': updatedItem.itemUuid,
        'calendar_id_alias': metadata.calendarIdAlias,
        'attendee_count': draft.attendeeCount,
        if (draft.durationMinutes != null)
          'duration_minutes': draft.durationMinutes,
      });
    } catch (error) {
      return _writeFailure(
        error,
        accountRef: accountRef,
        mutationDispatched: mutationDispatched,
      );
    } finally {
      authorized?.close();
    }
  }

  @override
  Future<CalendarWriteValidationResult> validateDelete(
    CalendarEventDeleteRequest request,
  ) async {
    final event = await _loadWritableCalendarEvent(
      accountId: request.accountId,
      expectedAccountRef: request.accountRef,
      eventItemUuid: request.eventItemUuid,
    );
    if (!event.ok) return event.toValidationResult();
    if (!_validEtag(request.reviewedEtag) ||
        request.reviewedEtag != event.item!.versionToken) {
      return const CalendarWriteValidationResult.failed(
        CalendarWriteErrorType.conflict,
      );
    }
    return event.toValidationResult();
  }

  @override
  Future<CalendarWriteResult> deleteEvent(
    CalendarEventDeleteRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    if (isCancelled?.call() ?? false) {
      return CalendarWriteResult._refused(
        CalendarWriteErrorType.transientNetwork,
      );
    }
    final validation = await validateDelete(request);
    if (!validation.ok) {
      return CalendarWriteResult._refused(
        validation.errorType!,
        affectedAccountRef: request.accountRef ?? validation.affectedAccountRef,
        missingOperation: validation.missingOperation,
      );
    }

    final account = validation.account!;
    final accountRef = account.accountUuid;
    GoogleConnectorAuthorizedApi<google_calendar.CalendarApi>? authorized;
    var mutationDispatched = false;
    try {
      final item = validation.item!;
      authorized = await _clientFactory.calendarApi(
        operations: const [GoogleConnectorOperation.calendarEventsWrite],
        mode: GoogleConnectorAuthMode.passive,
        expectedProviderAccountIdHash: account.providerAccountIdHash,
        knownGrantedScopes: _decodeScopes(account.grantedScopesJson),
      );
      if (isCancelled?.call() ?? false) {
        return CalendarWriteResult._refused(
          CalendarWriteErrorType.transientNetwork,
        );
      }
      mutationDispatched = true;
      await abortGoogleConnectorOperationOnCancellation(
        operation:
            google_calendar.CalendarApi(
              _CalendarConditionalClient(
                authorized.session.client,
                request.reviewedEtag!,
              ),
            ).events.delete(
              item.parentProviderItemId!,
              item.providerItemId!,
              sendUpdates: 'none',
            ),
        cancellationSignal: cancellationSignal,
        abort: authorized.close,
      );
      await _metadataRepository.markItemDeleted(
        accountId: account.id,
        itemUuid: item.itemUuid,
      );
      final metadata = _decodeMetadata(item.metadata);
      return CalendarWriteResult.ok({
        'status': 'executed',
        'action_type': 'calendar_delete',
        'provider': ConnectorProviderType.googleCalendar.storageValue,
        'account_id': account.id,
        'event_item_uuid': item.itemUuid,
        'calendar_id_alias': ?_metadataString(metadata['calendarIdAlias']),
        'attendee_count': _metadataInt(metadata['attendeeCount']) ?? 0,
      });
    } catch (error) {
      return _writeFailure(
        error,
        accountRef: accountRef,
        mutationDispatched: mutationDispatched,
      );
    } finally {
      authorized?.close();
    }
  }

  Future<_CalendarAccountLoadResult> _loadWritableCalendarAccount(
    int accountId, {
    required String? expectedAccountRef,
  }) async {
    if (accountId <= 0) {
      return const _CalendarAccountLoadResult.error(
        CalendarWriteErrorType.invalidTarget,
      );
    }
    final account = await _metadataRepository.getAccount(accountId);
    if (account == null) {
      return const _CalendarAccountLoadResult.error(
        CalendarWriteErrorType.notConnected,
      );
    }
    if (expectedAccountRef != null &&
        account.accountUuid != expectedAccountRef) {
      return const _CalendarAccountLoadResult.error(
        CalendarWriteErrorType.notConnected,
      );
    }
    if (ConnectorProviderType.fromStorageValue(account.provider) !=
        ConnectorProviderType.googleCalendar) {
      return const _CalendarAccountLoadResult.error(
        CalendarWriteErrorType.invalidTarget,
      );
    }
    final accountRef = account.accountUuid;
    if (account.status != ConnectorAccountStatuses.connected ||
        account.disconnectedAt != null) {
      return _CalendarAccountLoadResult.error(
        CalendarWriteErrorType.notConnected,
        accountRef: accountRef,
      );
    }
    if (!hasRequiredGoogleConnectorScopes(
      grantedScopes: _decodeScopes(account.grantedScopesJson),
      operation: GoogleConnectorOperation.calendarEventsWrite,
    )) {
      return _CalendarAccountLoadResult.error(
        CalendarWriteErrorType.scopeMissing,
        accountRef: accountRef,
      );
    }
    return _CalendarAccountLoadResult.ok(account);
  }

  Future<_CalendarEventLoadResult> _loadWritableCalendarEvent({
    required int accountId,
    required String? expectedAccountRef,
    required String eventItemUuid,
  }) async {
    final account = await _loadWritableCalendarAccount(
      accountId,
      expectedAccountRef: expectedAccountRef,
    );
    if (!account.ok) {
      return _CalendarEventLoadResult.error(
        account.errorType!,
        accountRef: account.accountRef,
      );
    }
    final item = await _metadataRepository.getItem(
      accountId: accountId,
      itemUuid: eventItemUuid,
      includeDeleted: false,
    );
    if (item == null ||
        ConnectorProviderType.fromStorageValue(item.provider) !=
            ConnectorProviderType.googleCalendar ||
        ConnectorItemKind.fromStorageValue(item.itemType) !=
            ConnectorItemKind.event) {
      return const _CalendarEventLoadResult.error(
        CalendarWriteErrorType.invalidTarget,
      );
    }
    if (_safeProviderId(item.providerItemId) == null ||
        _safeProviderId(item.parentProviderItemId) == null) {
      return const _CalendarEventLoadResult.error(
        CalendarWriteErrorType.providerHandleMissing,
      );
    }
    return _CalendarEventLoadResult.ok(account.account!, item);
  }

  Future<GoogleCalendarSummary?> _writableCalendar(
    google_calendar.CalendarApi api,
    String? calendarIdAlias,
  ) async {
    final requestedAlias = normalizeGoogleCalendarAlias(calendarIdAlias);
    final calendars = <GoogleCalendarSummary>[];
    String? pageToken;
    do {
      final response = await api.calendarList.list(
        maxResults: 50,
        minAccessRole: 'writer',
        pageToken: pageToken,
        showDeleted: false,
        showHidden: false,
        $fields: _calendarListFields,
      );
      for (final entry
          in response.items ?? const <google_calendar.CalendarListEntry>[]) {
        final id = _safeProviderId(entry.id);
        if (id == null) continue;
        final summary = GoogleCalendarSummary(
          providerCalendarId: id,
          calendarIdAlias: googleCalendarIdAlias(id),
          primary: entry.primary == true,
          timeZone: normalizeGoogleCalendarTimeZone(entry.timeZone),
        );
        if (requestedAlias != null &&
            summary.calendarIdAlias == requestedAlias) {
          return summary;
        }
        calendars.add(summary);
      }
      pageToken = response.nextPageToken;
    } while (pageToken?.trim().isNotEmpty == true && calendars.length < 50);
    if (requestedAlias != null) return null;
    for (final calendar in calendars) {
      if (calendar.primary) return calendar;
    }
    return calendars.isEmpty ? null : calendars.first;
  }

  /// Returns the live event an earlier attempt created under [eventId], or
  /// null when it was deleted since or cannot be read.
  Future<google_calendar.Event?> _eventFromEarlierAttempt(
    GoogleConnectorAuthorizedApi<google_calendar.CalendarApi> authorized, {
    required String providerCalendarId,
    required String eventId,
    Future<void>? cancellationSignal,
  }) async {
    Object? lookupError;
    try {
      final existing = await abortGoogleConnectorOperationOnCancellation(
        operation: authorized.api.events.get(
          providerCalendarId,
          eventId,
          $fields: _eventFields,
        ),
        cancellationSignal: cancellationSignal,
        abort: authorized.close,
      );
      if (existing.status != 'cancelled') return existing;
    } catch (error) {
      lookupError = error;
    }
    AppLogger.instance.event(
      LogEvents.agentCalendarMutationBlocked,
      fields: {
        'errorCode': LogValue.errorCode(AppErrorCode.operationInvalidState),
        'reason': LogValue.token(CalendarWriteErrorType.conflict.storageValue),
        if (lookupError != null)
          'errorRuntimeType': LogValue.errorType(lookupError),
      },
    );
    return null;
  }

  Future<ConnectorItem> _upsertEvent({
    required ConnectorAccount account,
    required GoogleCalendarEventMetadata metadata,
    String? itemUuid,
  }) {
    final item = metadata.toSyncItem();
    return _metadataRepository.upsertItem(
      itemUuid: itemUuid,
      accountId: account.id,
      provider: ConnectorProviderType.googleCalendar.storageValue,
      itemType: ConnectorItemKind.event.storageValue,
      providerItemIdHash: _hashProviderValue(
        kind: item.kind,
        scope: 'item',
        value: item.providerItemId,
      ),
      providerItemId: item.providerItemId,
      parentProviderItemId: _safeProviderId(item.parentProviderItemId),
      parentProviderItemIdHash: _hashOptionalProviderValue(
        kind: item.kind,
        scope: 'parent',
        value: item.parentProviderItemId,
      ),
      title: item.title,
      mimeType: item.mimeType,
      providerCreatedAt: item.providerCreatedAt,
      providerUpdatedAt: item.providerUpdatedAt,
      snippet: item.snippet,
      stableHash: _hashOptionalProviderValue(
        kind: item.kind,
        scope: 'stable',
        value: item.stableHashSource,
      ),
      versionToken: item.versionToken,
      metadata: item.metadata,
    );
  }
}

class CalendarEventCreateRequest {
  const CalendarEventCreateRequest({
    required this.accountId,
    this.accountRef,
    required this.draft,
    this.calendarIdAlias,
    this.idempotencyKey,
  });

  final int accountId;

  /// Account selected locally before building the action request.
  final String? accountRef;
  final AgentCalendarEventDraft draft;
  final String? calendarIdAlias;

  /// Stable key of the approved operation. When set, a retry after an unclear
  /// result finds the event the earlier attempt created instead of adding a
  /// second one.
  final String? idempotencyKey;
}

class CalendarEventUpdateRequest {
  const CalendarEventUpdateRequest({
    required this.accountId,
    this.accountRef,
    required this.eventItemUuid,
    this.reviewedEtag,
    required this.draft,
  });

  final int accountId;

  /// Account selected locally before building the action request.
  final String? accountRef;
  final String eventItemUuid;
  final String? reviewedEtag;
  final AgentCalendarEventDraft draft;
}

class CalendarEventDeleteRequest {
  const CalendarEventDeleteRequest({
    required this.accountId,
    this.accountRef,
    required this.eventItemUuid,
    this.reviewedEtag,
  });

  final int accountId;

  /// Account selected locally before building the action request.
  final String? accountRef;
  final String eventItemUuid;
  final String? reviewedEtag;
}

enum CalendarWriteErrorType {
  notConnected,
  scopeMissing,
  invalidTarget,
  invalidPayload,
  providerHandleMissing,
  conflict,
  transientNetwork,
  providerDenied,
  providerError;

  String get storageValue {
    return switch (this) {
      CalendarWriteErrorType.notConnected => 'not_connected',
      CalendarWriteErrorType.scopeMissing => 'scope_missing',
      CalendarWriteErrorType.invalidTarget => 'invalid_target',
      CalendarWriteErrorType.invalidPayload => 'invalid_payload',
      CalendarWriteErrorType.providerHandleMissing => 'provider_handle_missing',
      CalendarWriteErrorType.conflict => 'conflict',
      CalendarWriteErrorType.transientNetwork => 'transient_network',
      CalendarWriteErrorType.providerDenied => 'provider_denied',
      CalendarWriteErrorType.providerError => 'provider_error',
    };
  }
}

class CalendarWriteValidationResult {
  const CalendarWriteValidationResult._({
    required this.ok,
    this.errorType,
    this.account,
    this.item,
    this.missingOperation,
    this.affectedAccountRef,
  });

  const CalendarWriteValidationResult.ok({
    ConnectorAccount? account,
    ConnectorItem? item,
  }) : this._(ok: true, account: account, item: item);

  const CalendarWriteValidationResult.failed(
    CalendarWriteErrorType errorType, {
    GoogleConnectorOperation? missingOperation,
    String? affectedAccountRef,
  }) : this._(
         ok: false,
         errorType: errorType,
         missingOperation: missingOperation,
         affectedAccountRef: affectedAccountRef,
       );

  final bool ok;
  final CalendarWriteErrorType? errorType;
  final ConnectorAccount? account;
  final ConnectorItem? item;
  final GoogleConnectorOperation? missingOperation;
  final String? affectedAccountRef;
}

class CalendarWriteResult {
  const CalendarWriteResult({
    required this.data,
    this.errorType,
    this.preDispatchRefusal,
    this.affectedAccountRef,
    this.missingOperation,
  });

  factory CalendarWriteResult.ok(Map<String, dynamic> data) {
    return CalendarWriteResult(data: data);
  }

  factory CalendarWriteResult.failed(
    CalendarWriteErrorType errorType, {
    String? affectedAccountRef,
    GoogleConnectorOperation? missingOperation,
    bool outcomeUnknown = false,
  }) {
    return CalendarWriteResult(
      data: {
        'status': 'failed',
        'error_type': errorType.storageValue,
        if (outcomeUnknown) 'outcome_unknown': true,
      },
      errorType: errorType,
      affectedAccountRef: affectedAccountRef,
      missingOperation: missingOperation,
    );
  }

  factory CalendarWriteResult._refused(
    CalendarWriteErrorType errorType, {
    String? affectedAccountRef,
    GoogleConnectorOperation? missingOperation,
  }) {
    return CalendarWriteResult(
      data: {'status': 'failed', 'error_type': errorType.storageValue},
      errorType: errorType,
      preDispatchRefusal: CalendarPreDispatchRefusal._(),
      affectedAccountRef: affectedAccountRef,
      missingOperation: errorType == CalendarWriteErrorType.scopeMissing
          ? missingOperation ?? GoogleConnectorOperation.calendarEventsWrite
          : null,
    );
  }

  final Map<String, dynamic> data;
  final CalendarWriteErrorType? errorType;
  final CalendarPreDispatchRefusal? preDispatchRefusal;
  final String? affectedAccountRef;
  final GoogleConnectorOperation? missingOperation;

  bool get ok => errorType == null;
}

class _CalendarAccountLoadResult {
  const _CalendarAccountLoadResult.ok(this.account)
    : errorType = null,
      accountRef = null;

  const _CalendarAccountLoadResult.error(this.errorType, {this.accountRef})
    : account = null;

  final ConnectorAccount? account;
  final CalendarWriteErrorType? errorType;
  final String? accountRef;

  bool get ok => account != null;

  CalendarWriteValidationResult toValidationResult() {
    return ok
        ? CalendarWriteValidationResult.ok(account: account)
        : CalendarWriteValidationResult.failed(
            errorType!,
            affectedAccountRef: accountRef,
            missingOperation: errorType == CalendarWriteErrorType.scopeMissing
                ? GoogleConnectorOperation.calendarEventsWrite
                : null,
          );
  }
}

class _CalendarEventLoadResult {
  const _CalendarEventLoadResult.ok(this.account, this.item)
    : errorType = null,
      accountRef = null;

  const _CalendarEventLoadResult.error(this.errorType, {this.accountRef})
    : account = null,
      item = null;

  final ConnectorAccount? account;
  final ConnectorItem? item;
  final CalendarWriteErrorType? errorType;
  final String? accountRef;

  bool get ok => account != null && item != null;

  CalendarWriteValidationResult toValidationResult() {
    return ok
        ? CalendarWriteValidationResult.ok(account: account, item: item)
        : CalendarWriteValidationResult.failed(
            errorType!,
            affectedAccountRef: accountRef,
            missingOperation: errorType == CalendarWriteErrorType.scopeMissing
                ? GoogleConnectorOperation.calendarEventsWrite
                : null,
          );
  }
}

bool _validWritableDraft(AgentCalendarEventDraft draft) {
  if (draft.status != AgentCalendarEventDraftStatus.ready ||
      !draft.validate().isValid) {
    return false;
  }
  final start = tryResolveGoogleCalendarDateTime(
    draft.startTime,
    draft.timeZone,
  );
  final end = tryResolveGoogleCalendarDateTime(draft.endTime, draft.timeZone);
  return start != null && end != null && end.isAfter(start);
}

/// The provider body used for create and update approval previews.
Map<String, dynamic> googleCalendarEventPayload(
  AgentCalendarEventDraft draft,
) => _apiEventFromDraft(draft.normalizedForSave()).toJson();

google_calendar.Event _apiEventFromDraft(AgentCalendarEventDraft draft) {
  final descriptionParts = <String>[
    if (draft.description.trim().isNotEmpty) draft.description.trimRight(),
    if (draft.conferencingNote.trim().isNotEmpty)
      'Conferencing note:\n${draft.conferencingNote.trimRight()}',
  ];
  final attendees = draft.attendees
      .map((email) => google_calendar.EventAttendee(email: email))
      .toList(growable: false);
  return google_calendar.Event(
    summary: draft.title.trim(),
    location: draft.location.trim().isEmpty ? null : draft.location.trim(),
    description: descriptionParts.isEmpty
        ? null
        : descriptionParts.join('\n\n'),
    start: _apiEventDateTime(draft.startTime, draft.timeZone),
    end: _apiEventDateTime(draft.endTime, draft.timeZone),
    attendees: attendees.isEmpty ? null : attendees,
  );
}

/// Lowercase sha256 hex: 64 characters of 0-9a-f, which Google accepts as a
/// client-supplied (base32hex) event id.
String _idempotentEventId(String idempotencyKey) => sha256
    .convert(utf8.encode('unbound_calendar_event_id_v1:$idempotencyKey'))
    .toString();

google_calendar.EventDateTime _apiEventDateTime(String value, String timeZone) {
  final parsed =
      tryResolveGoogleCalendarDateTime(value, timeZone) ??
      (throw const FormatException('Invalid calendar time'));
  final safeTimeZone = normalizeGoogleCalendarTimeZone(timeZone);
  return google_calendar.EventDateTime(
    dateTime: parsed,
    // Google accepts IANA zones here; fixed offsets are already represented
    // by the resolved instant and must not be sent as IANA identifiers.
    timeZone:
        safeTimeZone == 'Z' ||
            safeTimeZone?.startsWith('+') == true ||
            safeTimeZone?.startsWith('-') == true
        ? null
        : safeTimeZone,
  );
}

GoogleCalendarSummary _summaryFromItem(ConnectorItem item) {
  final metadata = _decodeMetadata(item.metadata);
  final alias =
      normalizeGoogleCalendarAlias(metadata['calendarIdAlias']) ??
      googleCalendarIdAlias(item.parentProviderItemId!);
  return GoogleCalendarSummary(
    providerCalendarId: item.parentProviderItemId!,
    calendarIdAlias: alias,
    primary: false,
    timeZone: normalizeGoogleCalendarTimeZone(
      _metadataString(metadata['timeZone']),
    ),
  );
}

String? _calendarAliasFromItem(ConnectorItem item) {
  return normalizeGoogleCalendarAlias(
    _decodeMetadata(item.metadata)['calendarIdAlias'],
  );
}

CalendarWriteResult _writeFailure(
  Object error, {
  required String accountRef,
  required bool mutationDispatched,
}) {
  final type = _errorType(error);
  final missingScopes = error is GoogleConnectorAuthException
      ? error.missingScopes
      : const <String>[];
  final listOnlyMissing =
      missingScopes.contains(
        google_calendar.CalendarApi.calendarCalendarlistReadonlyScope,
      ) &&
      !missingScopes.contains(google_calendar.CalendarApi.calendarEventsScope);
  final missingOperation = listOnlyMissing
      ? GoogleConnectorOperation.calendarListRead
      : null;
  return mutationDispatched
      ? CalendarWriteResult.failed(
          type,
          affectedAccountRef: accountRef,
          missingOperation: missingOperation,
          // The request left the device and no answer came back, so Google
          // may have applied the change; a provider status is a definite no.
          outcomeUnknown:
              error is TimeoutException ||
              error is http.ClientException ||
              error is SocketException,
        )
      : CalendarWriteResult._refused(
          type,
          affectedAccountRef: accountRef,
          missingOperation: missingOperation,
        );
}

CalendarWriteErrorType _errorType(Object error) {
  if (error is GoogleConnectorAuthException) {
    return switch (error.type) {
      GoogleConnectorAuthErrorType.notConnected =>
        CalendarWriteErrorType.notConnected,
      GoogleConnectorAuthErrorType.scopeMissing =>
        CalendarWriteErrorType.scopeMissing,
      GoogleConnectorAuthErrorType.transientNetwork =>
        CalendarWriteErrorType.transientNetwork,
      GoogleConnectorAuthErrorType.authUnavailable ||
      GoogleConnectorAuthErrorType.providerError ||
      GoogleConnectorAuthErrorType.userCancelled =>
        CalendarWriteErrorType.providerError,
    };
  }
  if (error is TimeoutException || error is http.ClientException) {
    return CalendarWriteErrorType.transientNetwork;
  }
  if (error is google_calendar.DetailedApiRequestError && error.status == 412) {
    AppLogger.instance.event(
      LogEvents.agentCalendarMutationBlocked,
      fields: {
        'errorCode': LogValue.errorCode(AppErrorCode.operationInvalidState),
        'reason': LogValue.token(CalendarWriteErrorType.conflict.storageValue),
        'errorRuntimeType': LogValue.errorType(error),
      },
    );
    return CalendarWriteErrorType.conflict;
  }
  if (_isRateLimitedCalendarError(error)) {
    return CalendarWriteErrorType.transientNetwork;
  }
  if (error is google_calendar.DetailedApiRequestError && error.status == 403) {
    return CalendarWriteErrorType.providerDenied;
  }
  return CalendarWriteErrorType.providerError;
}

bool _isRateLimitedCalendarError(Object error) {
  if (error is google_calendar.DetailedApiRequestError) {
    if (error.status == 429) return true;
    for (final detail in error.errors) {
      final reason = detail.reason?.toLowerCase();
      if (reason == 'ratelimitexceeded' ||
          reason == 'userratelimitexceeded' ||
          reason == 'quotaexceeded' ||
          reason == 'dailylimitexceeded') {
        return true;
      }
    }
  }
  if (error is google_calendar.ApiRequestError) {
    final message = error.message?.toLowerCase() ?? '';
    return message.contains('rate limit') || message.contains('quota');
  }
  return false;
}

String _hashProviderValue({
  required ConnectorItemKind kind,
  required String scope,
  required String value,
}) {
  return sha256
      .convert(
        utf8.encode(
          'connector_metadata_v1:${ConnectorProviderType.googleCalendar.storageValue}:'
          '${kind.storageValue}:$scope:$value',
        ),
      )
      .toString();
}

String? _hashOptionalProviderValue({
  required ConnectorItemKind kind,
  required String scope,
  required String? value,
}) {
  final safe = _safeProviderId(value);
  if (safe == null) return null;
  return _hashProviderValue(kind: kind, scope: scope, value: safe);
}

String? _safeProviderId(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty || trimmed.length > 512) return null;
  if (RegExp(r'[\x00-\x1F\x7F]').hasMatch(trimmed)) return null;
  return trimmed;
}

Map<String, dynamic> _decodeMetadata(String? encoded) {
  if (encoded == null || encoded.isEmpty) return const {};
  try {
    final decoded = jsonDecode(encoded);
    if (decoded is Map<String, dynamic>) return decoded;
    if (decoded is Map) {
      return decoded.map((key, value) => MapEntry(key.toString(), value));
    }
  } on FormatException {
    return const {};
  }
  return const {};
}

String? _metadataString(Object? raw) {
  final value = raw?.toString().trim();
  return value == null || value.isEmpty ? null : value;
}

int? _metadataInt(Object? raw) {
  if (raw is num) return raw.toInt();
  return int.tryParse(raw?.toString() ?? '');
}

List<String> _decodeScopes(String encoded) => decodeConnectorScopes(encoded);

// Google Calendar documents If-Match for conditional event update/delete.
// The generated API has no header argument, so scope the header to this
// mutation's client instead of changing shared authentication state.
class _CalendarConditionalClient extends http.BaseClient {
  _CalendarConditionalClient(this.inner, this.etag);
  final http.Client inner;
  final String etag;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request.method == 'PUT' || request.method == 'DELETE') {
      request.headers['If-Match'] = etag;
    }
    return inner.send(request);
  }
}

bool _validEtag(String? value) =>
    value != null &&
    value.length >= 2 &&
    value.length <= 512 &&
    value.startsWith('"') &&
    value.endsWith('"') &&
    !RegExp(r'[\x00-\x1F\x7F]').hasMatch(value);

/// Evidence minted only before invoking any provider mutation.
/// One receipt authorizes at most one attempted repository recovery.
class CalendarPreDispatchRefusal {
  CalendarPreDispatchRefusal._();
  bool _consumed = false;
  bool consume() {
    if (_consumed) return false;
    _consumed = true;
    return true;
  }
}
