// SPDX-License-Identifier: MIT
import { describe, expect, test } from 'bun:test';
import { renderToStaticMarkup } from 'react-dom/server';
import SupportPage from './support/page';
import SecurityPage from './security/page';

function text(html: string): string {
  return html.replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ');
}

function answer(html: string, question: string): string {
  const item = html.match(/<details\b[\s\S]*?<\/details>/g)
    ?.find((entry) => text(entry).includes(question));
  expect(item).not.toBe(undefined);
  return text(item!);
}

describe('agent support and security disclosures', () => {
  const support = renderToStaticMarkup(<SupportPage />);
  const security = text(renderToStaticMarkup(<SecurityPage />));

  test('keeps setup help accessible in the existing closed FAQ', () => {
    expect(support).not.toContain('<details open');
    expect(support.match(/<h1\b/g)).toHaveLength(1);
    expect(support).toMatch(/href="\/connector\/?"/);
    expect(support).toMatch(/href="\/security\/?"/);
    const pairing = answer(support, 'How do I pair my Hermes agent?');
    expect(pairing).toContain('one-time command');
    expect(pairing).toContain('expires after 10 minutes');
    expect(pairing).toContain('separate QR pairing');
    expect(pairing).toContain('confirming on both');
  });

  test('opens the FAQ with what the first Google sign-in changes', () => {
    const question =
      'What happens when I first sign in with Google to an account I already have?';
    expect(text(support.match(/<details\b[\s\S]*?<\/details>/)![0])).toContain(question);
    const google = answer(support, question);
    for (const disclosure of [
      'If your Google address is also the email of that account, you keep the account, its chats, and your subscription, and Google becomes its only sign-in.',
      'Your old password, Apple sign-in, and any second factor are removed.',
      'Your other devices are signed out; sign in there with Google again.',
      'If you use sync, each device will need your sync passphrase',
      'Without it, the synced copies in the cloud cannot be opened; chats saved on a device stay there.',
      'If you want a password again, wait a minute, sign out, choose Use Email, and then choose Forgot password.',
      'Apple sign-in cannot be added to an account that already exists.',
      'If your Google address differs from the account&#x27;s email, Google opens a separate account and your chats stay in the first one.',
      'If you already sign in to this account with Google, nothing changes.',
    ]) expect(google).toContain(disclosure);
  });

  test('says right after the backup question what to do before a restore', () => {
    const question = 'What should I do before I restore a backup?';
    const questions = support.match(/<summary\b[\s\S]*?<\/summary>/g)!.map((item) => text(item).trim());
    const backup = questions.findIndex((item) =>
      item.includes('How do I export or back up my conversations?'));
    expect(backup).toBeGreaterThan(-1);
    expect(questions[backup + 1]).toContain(question);
    const restore = answer(support, question);
    // Each step protects the one after it, so the order matters too.
    let end = -1;
    for (const advice of [
      // The older versions bring auto-delete back, so the update stops the reader
      // before the first step.
      'Update the app first.',
      'Restore only in version 1.5.255 or later, and update without uninstalling the app. In version 1.5.254 or earlier, a restore can turn &quot;Auto-delete Old Chats&quot; on again. Old chats can disappear while &quot;Restore Complete&quot; is still open, with Cloud Sync also in the cloud and on other devices. Turning it off before the restore does not help there: the backup still has it on. If the update is not available to you yet, wait for it. If you cannot wait, contact us before restoring or reopening.',
      'If you use Cloud Sync, turn auto-delete off on all your devices.',
      'Your other devices do not know about the restore. If auto-delete is on there, they can delete the restored old chats everywhere.',
      // A new backup can delete the oldest one, so the copies come before it.
      'Before you restore.',
      'A restore replaces the chats on your device.',
      'Copy every backup you need out of all folders and connected storage UnboundChat uses: it deletes its oldest backups there. Its buttons copy only the newest local backup; take remote ones from their storage. If you cannot get a copy, contact us before you make a new backup or restore.',
      'If you need to keep changes made since that backup, check &quot;Backup Targets&quot; (by default also a connected Google Drive), make a new backup, and copy that exact file too.',
      'Check that you know the password (&quot;Security Key&quot; in the app) of each encrypted backup, also the new one. If you do not, or cannot copy the new file, do not restore: contact us.',
      // The next start can delete old chats, and unlocking sync can delete them in
      // the cloud, so both conditions come before the advice to open the app.
      'If &quot;Restore Complete&quot; already appeared in version 1.5.254 or earlier.',
      'The update does not protect a restore that you made before it. If you already reopened the app and auto-delete may be on from the backup or Cloud Sync, turn it off at once (Settings → Data; on a phone, Settings → Advanced Settings → Data). If you cannot reach that setting, close the app completely (see below). Contact us either way. If &quot;Restore Complete&quot; is still open, press OK, then press Cancel if the app asks about Cloud Sync. If the app stays open, close it completely. If auto-delete may be on, or chats are missing, keep the app closed and the backup file safe, and contact us. Otherwise, copy the backup file as above if you can reach it without the app, and update the app; if you cannot update, keep the app closed and contact us. Then open it and check the settings that came back, such as &quot;Automatic Backups&quot; and, in some versions, diagnostics (&quot;Help Improve UnboundChat&quot;).',
      // Signing out or a second restore in the same run can delete the previous
      // chats. A closed window or screen does not always end the run.
      'If a restore fails or the account does not open.',
      'Do not uninstall the app, clear its data, sign out, or restore again yet. Keep a separate copy of the backup file. Close the app completely: on a computer, choose Quit from its tray or menu bar icon, if shown; on Android, press Force stop in the system settings under Apps. If you cannot save that copy without reopening the app, keep it closed and contact us. If auto-delete may be on from the backup or Cloud Sync, contact us before you open the app. Otherwise, update the app; if you cannot yet, keep it closed, and wait or contact us. Then open it. If chats are missing or the account still does not open, contact us.',
    ]) {
      expect(restore).toContain(advice);
      expect(restore.indexOf(advice)).toBeGreaterThan(end);
      end = restore.indexOf(advice);
    }
  });

  test('scopes ciphertext-only protection to Encrypted connections', () => {
    const mode = answer(support, 'What does Encrypted mean?');
    for (const disclosure of [
      'stores ciphertext',
      'Simple (legacy) relay path can process readable messages',
      'does not silently fall back',
      'model and tool services still process the content',
    ]) expect(mode).toContain(disclosure);
    for (const disclosure of [
      'The hosted Mailbox routes and stores ciphertext',
      'The older relay path can process readable messages',
      'connection IP addresses and registered push targets',
      'This is content privacy, not anonymity',
      'compromised device or server',
    ]) expect(security).toContain(disclosure);
  });

  test('does not promise historic access or erasure of received content', () => {
    const adding = answer(support, 'How do I add a second device?');
    expect(adding).toContain('does not automatically grant access to old encrypted');
    const removing = answer(support, 'How do I remove a device or an agent?');
    for (const disclosure of [
      'offline device can leave the change pending',
      'Content it already received is not erased',
      'after server confirmation',
      'Saved local chats remain',
      'does not uninstall Hermes or delete your server',
    ]) expect(removing).toContain(disclosure);
    expect(security).toContain('authority for retry');
  });

  test('keeps wake hints content-free and capacity recovery conditional', () => {
    const notifications = answer(support, 'Do push notifications contain my messages?');
    expect(notifications).toContain('content-free wake hint');
    expect(notifications).toContain('No message text, conversation title, or attachment');
    expect(notifications).toContain('decrypts it on your device');
    const capacity = answer(support, 'What if the Mailbox is full?');
    expect(capacity).toContain('1.5.209 and later');
    expect(capacity).toContain('with a relay that supports backlog draining');
    expect(capacity).toContain('New sends may pause');
    expect(security).toContain('offline devices can delay cleanup');
  });
});
