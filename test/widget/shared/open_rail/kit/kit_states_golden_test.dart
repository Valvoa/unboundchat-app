// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/key_field.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/option_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/radio_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/state_card.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/swipe_row.dart';

import '../../../../helpers/open_rail_golden_harness.dart';

void main() {
  for (final brightness in [Brightness.light, Brightness.dark]) {
    for (final direction in [TextDirection.ltr, TextDirection.rtl]) {
      testWidgets('kit states ${brightness.name} ${direction.name}', (
        tester,
      ) async {
        final key = TextEditingController(text: 'sk-open-rail-example');
        addTearDown(key.dispose);
        await pumpOpenRailGolden(
          tester,
          brightness: brightness,
          textDirection: direction,
          formFactor: OpenRailFormFactor.desktop,
          home: Builder(
            builder: (context) {
              final c = context.chroma;
              return Scaffold(
                backgroundColor: c.canvas,
                body: Padding(
                  padding: const EdgeInsets.all(40),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            const CtaButton(
                              label: 'Validating',
                              busy: true,
                              busyLabel: 'Validating',
                            ),
                            const SizedBox(height: 18),
                            const CtaButton(label: 'Unavailable'),
                            const SizedBox(height: 18),
                            KeyField(
                              controller: key,
                              label: 'API key',
                              state: KeyFieldState.ok,
                            ),
                            const SizedBox(height: 18),
                            KeyField(
                              controller: key,
                              label: 'API key',
                              state: KeyFieldState.bad,
                            ),
                            const SizedBox(height: 18),
                            KeyField(
                              controller: key,
                              label: 'API key',
                              state: KeyFieldState.busy,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 28),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            OptionCard(
                              icon: Icons.shield,
                              title: 'Ask each time',
                              onTap: () {},
                            ),
                            const SizedBox(height: 18),
                            RadioCard(
                              value: 0,
                              groupValue: 1,
                              title: 'English',
                              subtitle: 'English',
                              onChanged: (_) {},
                            ),
                            const SizedBox(height: 18),
                            const StateCard(
                              icon: Icons.star,
                              tone: StateCardTone.acc,
                              title: 'Ready',
                              subtitle: 'Choose an option.',
                            ),
                            const StateCard(
                              icon: Icons.warning_amber,
                              tone: StateCardTone.warn,
                              title: 'Check this',
                              subtitle: 'One step remains.',
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 28),
                      Expanded(
                        child: Column(
                          children: [
                            SwipeRow(
                              startAction: SwipeAction(
                                icon: Icons.delete,
                                label: 'Delete',
                                tone: c.danger,
                                toneContainer: c.dangerContainer,
                                onTriggered: () {},
                              ),
                              child: const SizedBox(
                                height: 72,
                                child: Center(child: Text('Start row')),
                              ),
                            ),
                            const SizedBox(height: 18),
                            SwipeRow(
                              endAction: SwipeAction(
                                icon: Icons.star,
                                label: 'Favorite',
                                tone: c.warning,
                                toneContainer: c.warningContainer,
                                onTriggered: () {},
                              ),
                              child: const SizedBox(
                                height: 72,
                                child: Center(child: Text('End row')),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        );
        final rtl = direction == TextDirection.rtl;
        final start = await tester.startGesture(
          tester.getCenter(find.text('Start row')),
        );
        await start.moveBy(Offset(rtl ? 110 : -110, 0));
        await tester.pump();
        final end = await tester.startGesture(
          tester.getCenter(find.text('End row')),
        );
        await end.moveBy(Offset(rtl ? -110 : 110, 0));
        await tester.pump();
        await expectLater(
          find.byType(Scaffold),
          matchesGoldenFile(
            'goldens/kit_states_${brightness.name}_${direction.name}.png',
          ),
        );
        await start.up();
        await end.up();
      });
    }
  }
}
