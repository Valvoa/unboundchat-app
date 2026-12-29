// SPDX-License-Identifier: MIT
import 'package:unboundchat/shared/widgets/app_canvas.dart';
import '../../helpers/agent_free_tier_fixtures.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import '../../helpers/test_data_builders.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import '../../helpers/mock_services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import '../../helpers/open_rail_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';
import '../models/model_picker_fixtures.dart';

void main() {
  setUp(() => AppConfig.debugApplePureByokOverride = false);
  tearDown(() => AppConfig.debugApplePureByokOverride = null);
  for (final brightness in Brightness.values) {
    for (final form in [OpenRailFormFactor.phone, OpenRailFormFactor.desktop]) {
      for (final picker in [false, true]) {
        testWidgets(
          '${picker ? 'picker' : 'strip'} ${brightness.name} ${form.name}',
          (tester) async {
            await initTestPreferences(
              values: {'last_used_model_key': testModelGpt4o.uniqueKey},
            );
            final setup = createTestOverrides(
              hasApiKey: false,
              isFreeTierMode: true,
              freeTierStatus: FreeTierStatus.zero(),
              // Representative cached free-proxy catalog, filtered when an agent is added.
              models: pickerModels
                  .where(
                    (model) => model.provider == ApiProviderType.openRouter,
                  )
                  .toList(),
            );
            final network = MockOpenRouterService();
            when(() => network.isFreeTier).thenReturn(true);
            await pumpOpenRailGolden(
              tester,
              brightness: brightness,
              formFactor: form,
              home: AppCanvas(
                child: picker ? const PickerLaunch() : const ChatScreen(),
              ),
              overrides: [
                chatNowProvider.overrideWithValue(DateTime(2026, 1, 1, 22)),
                ...setup.overrides.where(
                  (entry) => entry.origin != isFreeTierModeProvider,
                ),
                asyncOpenRouterServiceProvider.overrideWith(
                  (_) async => network,
                ),
                cachedAgentProfilesProvider.overrideWithValue(const {
                  'openclaw-long': AgentProfile(
                    engine: AgentEngineKind.openclaw,
                    state: AgentProfileState.ready,
                    capabilities: AgentCapabilities.openclaw,
                  ),
                }),
                ...streamOverrides(
                  settled: true,
                  conversations: [
                    for (var i = 1; i <= 25; i++)
                      buildTestConversation(
                        id: i,
                        title: 'Representative saved conversation $i',
                      ),
                  ],
                ),
                chatEngineCatalogProvider.overrideWith(
                  (_) => Stream.value(agents),
                ),
                savedFreeTierAgentPresenceProvider.overrideWith(
                  (_) async => true,
                ),
                entitlementAccessProvider.overrideWithValue(
                  const EntitlementAccessState(
                    pro: EntitlementDecision.denied,
                    sync: EntitlementDecision.denied,
                  ),
                ),
              ],
            );
            await tester.pumpAndSettle();
            if (picker) {
              await tester.tap(find.text('Open picker'));
              await tester.pumpAndSettle();
              expect(find.text(testModelGpt4o.name), findsNothing);
              expect(
                find.text(AppLocalizationsEn().freeTierModelsInfo),
                findsNothing,
              );
            } else {
              expect(
                find.text(AppLocalizationsEn().freeTierOffWithAgent),
                findsOneWidget,
              );
            }
            expect(tester.takeException(), isNull);
            await expectLater(
              find.byType(MaterialApp),
              matchesGoldenFile(
                'goldens/agent_free_${picker ? 'picker' : 'strip'}_${brightness.name}_${form.name}.png',
              ),
            );
            if (!picker) {
              // Exercise the real screen's send callback, before ChatSender/network.
              clearInteractions(network);
              final input = tester.widget<ChatInput>(find.byType(ChatInput));
              expect(await input.onSend('SECRET_PROMPT', const []), isFalse);
              verifyZeroInteractions(network);
              await tester.pumpAndSettle();
            }
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
            await setup.db.close();
            await tester.pump(const Duration(milliseconds: 1));
          },
        );
      }
    }
  }
}
