// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/services/agent/browser/browser_field_sensitivity.dart';

void main() {
  test('classifies credential fields', () {
    expect(
      classifyBrowserFormField(inputType: 'password'),
      BrowserFormFieldSensitivity.credential,
    );
    expect(
      classifyBrowserFormField(inputType: 'text', autocomplete: 'new-password'),
      BrowserFormFieldSensitivity.credential,
    );
    expect(
      classifyBrowserFormField(inputType: 'text', name: 'user_pwd'),
      BrowserFormFieldSensitivity.credential,
    );
  });

  test('classifies payment fields', () {
    expect(
      classifyBrowserFormField(inputType: 'text', autocomplete: 'cc-number'),
      BrowserFormFieldSensitivity.payment,
    );
    expect(
      classifyBrowserFormField(inputType: 'text', label: 'Card number'),
      BrowserFormFieldSensitivity.payment,
    );
    expect(
      classifyBrowserFormField(inputType: 'text', name: 'cvv'),
      BrowserFormFieldSensitivity.payment,
    );
  });

  test('classifies one-time codes and government ids', () {
    expect(
      classifyBrowserFormField(
        inputType: 'text',
        autocomplete: 'one-time-code',
      ),
      BrowserFormFieldSensitivity.oneTimeCode,
    );
    expect(
      classifyBrowserFormField(inputType: 'text', label: 'Verification code'),
      BrowserFormFieldSensitivity.oneTimeCode,
    );
    expect(
      classifyBrowserFormField(inputType: 'text', label: 'Passport number'),
      BrowserFormFieldSensitivity.governmentId,
    );
    expect(
      classifyBrowserFormField(inputType: 'text', name: 'ssn'),
      BrowserFormFieldSensitivity.governmentId,
    );
  });

  test('classifies personal fields', () {
    expect(
      classifyBrowserFormField(inputType: 'email'),
      BrowserFormFieldSensitivity.personal,
    );
    expect(
      classifyBrowserFormField(inputType: 'text', autocomplete: 'given-name'),
      BrowserFormFieldSensitivity.personal,
    );
    expect(
      classifyBrowserFormField(inputType: 'text', label: 'Street address'),
      BrowserFormFieldSensitivity.personal,
    );
  });

  test('classifies benign fields as safe and hidden as unknown', () {
    expect(
      classifyBrowserFormField(inputType: 'text', label: 'Search'),
      BrowserFormFieldSensitivity.safe,
    );
    expect(
      classifyBrowserFormField(inputType: 'text', name: 'q'),
      BrowserFormFieldSensitivity.safe,
    );
    expect(
      classifyBrowserFormField(inputType: 'hidden'),
      BrowserFormFieldSensitivity.unknown,
    );
  });

  test('normalizes separators before matching terms', () {
    expect(
      classifyBrowserFormField(inputType: 'text', name: 'first-name'),
      BrowserFormFieldSensitivity.personal,
    );
    expect(
      classifyBrowserFormField(inputType: 'text', name: 'card_number'),
      BrowserFormFieldSensitivity.payment,
    );
  });
}
