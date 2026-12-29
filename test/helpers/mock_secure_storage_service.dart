// SPDX-License-Identifier: MIT
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

/// Behaviour-free mock; each test owns its stubs and expectations.
class MockSecureStorageService extends Mock implements SecureStorageService {}
