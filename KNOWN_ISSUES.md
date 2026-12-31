# Known issues

These are problems we have seen ourselves or confirmed in the code. The list is
not complete, and being on it does not mean a fix has a date.

Version numbers are those of the published apps. You can see yours in Settings,
under About.

## Accounts and sync

### Cloud Sync stops after "This account already contains data"

**What happens.** You use the app as a guest, sign in to an account that already
has chats in the cloud, and import your guest chats. The app shows a message
that starts with "This account already contains data". After that, Cloud Sync
shows "Sync disabled" or "Sync error" and does not start again. New chats on
this device are not uploaded either.

**Your chats.** They are safe on this device, including the imported ones.

**What to do.** Do not uninstall the app, clear its data or erase the device.
The chats that did not sync exist only there. Export the important ones or make
a backup.

### An account with 12 words may not start to sync by itself

**What happens.** You create an account with a 12-word recovery phrase on your
first device. In version 1.5.255 and earlier, Cloud Sync then shows "Sync
disabled", and your chats are not uploaded by themselves, even with Pro.

Version 1.5.256 lets you choose when you create the account. With **Sync this
account with Pro** on, sync can start by itself once you have Pro. It may still
wait for you: for an answer about your guest chats, for a confirmation, or for
another try after an error. Until then some or all of your chats may not be in
the cloud. So check it as described below.

If you leave the choice off, your chats are not uploaded until you press **Sync
Now** or sign in to this account again. The update does not turn sync on for an
account that you already have.

**What to do.** Open Settings → Data → Cloud Sync (on a phone, Settings →
Advanced Settings → Data → Cloud Sync) and look at what it shows, also if you
turned the choice on. If it shows **Retry** or **Sync Now**, press it. If it is
syncing already, let it finish. If the app asks you something, answer it. Wait
until it shows "Sync complete" or "All synced". New files in your messages are
uploaded only if **Sync Attachments** is on. Copies saved in a chat or project
workspace can be uploaded even when it is off.

This message alone does not prove that everything is in the cloud. Before you
erase or give away the first device, open your chats on the second one, check
that they and the attachments you need are there, and keep a backup.

### A new device may ask for a passphrase you never made

**What happens.** You sign in with your 12 words on a new device, and the app
asks for a passphrase. An account with 12 words has no separate passphrase.
This happens in version 1.5.254 and earlier. Version 1.5.255 has a fix for the
main cause. It can still happen if the connection fails during sign-in.

**Your chats.** The chats in the cloud and on your first device are not changed.

**What to do.** Do not reset your encrypted data. Check the connection, sign out
on the new device and sign in with the 12 words again.

### With a 12-word account, the sign-in server could work out the key

**What happens.** The app makes one password from your 12 words. It sends that
password to the sign-in server, and it also makes the Cloud Sync key from it,
together with a salt stored on the server. Someone who controls that server and
records the password when you sign up or sign in could work out the key and read
your synced chats. The 12 words themselves are not sent.

**Who is affected.** Only accounts with 12 words that use Cloud Sync. An
outsider cannot use this, and a stolen database alone does not contain the
readable password. Accounts with a separate sync passphrase are not affected,
unless the passphrase is the same as the sign-in password.

**What to do.** If you do not want to trust the server with this, use an email
or Google account with a separate sync passphrase, and make it different from
your sign-in password. Or use the app without an account. Your chats then stay
on the device and are not synced.

### Usage-cost records are synced without encryption

**What happens.** With Cloud Sync on, the app also uploads a record of what each
model request cost. These records are not encrypted on the device. The sync
server can read the model, cost, token counts, time, the identifiers of the
chat, message and request, and a short hash made from the API key. The hash does
not contain the key.

**Your chats.** The text of your messages is not in these records. It is
encrypted before upload.

Deleting a chat does not delete its cost records. Wiping your cloud data or
deleting your account does.

**What to do.** If you do not want the server to have this, do not use Cloud
Sync.

### After you sign in, new chats may not sync until you restart the app

**What happens.** You sign in while the app is open. Changes from your other
devices arrive, but new chats and messages from this device are not uploaded by
themselves until you close the app completely and open it again. The app does
not say that they are waiting. This happens in version 1.5.254 and earlier.
Version 1.5.255 has a fix.

**Who is affected.** We have seen it on Linux and Android after every sign-in
that we checked. The cause is in code that all versions of the app share.

**Your chats.** They are safe on this device, but until they are uploaded they
exist only there.

**What to do.** Update the app. In an older version, close the app completely
after you sign in and open it again, or open Settings → Data → Cloud Sync (on a
phone, Settings → Advanced Settings → Data → Cloud Sync) and press **Sync Now**.
Before you erase or replace the device, open the new chats on another device and
check that their latest messages and files are there. If you have no other
device, first save a backup as described in **Before you restore** below, or
write to us. Do not erase the device until you have that copy.

### Restored chats may stay on one device

**What happens.** You restore a backup while signed in. The app may say "All
synced" although some restored chats were not uploaded.

**What to do.** Keep the backup file. Before you erase or replace the device,
check on another device that the chats are there.

### Sometimes the app does not open after you sign out

**What happens.** Right after you sign out, the app sometimes shows "UnboundChat
couldn't start", and **Try again** does not help. This happens rarely. The app
opens the guest database twice at the same time, and one of the two attempts
fails.

**Who is affected.** We have seen it on Android. The cause is in code that all
versions of the app share, so it may happen on other systems too. This happens
in version 1.5.254 and earlier. Version 1.5.255 has a fix.

**Your chats.** They are safe. Nothing was deleted.

**What to do.** Close the app completely and open it again. If Android shows the
same screen again, find UnboundChat in the system settings under Apps, press
**Force stop** and open the app. Do not uninstall the app or clear its data.

## Chats

### Older versions can send your first message to OpenRouter to name the chat

**What happens.** The app asks an AI model for a short name for each new chat
and sends it your first message. In version 1.5.254 and earlier, this goes to
OpenRouter by default, even if your own server, OpenAI or Google answers the
chat. If no OpenRouter key is saved in the app and free messages are available
to you, it goes to OpenRouter through the free UnboundChat server function.
Version 1.5.255 has a fix. The name comes from the service that answers the
chat, or the app makes it on your device from the first words of your message. A
different model that you chose for chat names stays chosen. If you chose the old
default, Gemini 3 Flash Preview on OpenRouter, yourself, choose it again after
the update: the app cannot tell it from the automatic setting. A title that
OpenRouter makes without a key of yours goes through our free server function,
which chooses the model itself.

**What to do.** Update the app. In an older version, open Settings → AI · API
keys → Helper Models (on a phone, Settings → Advanced Settings → Helper Models)
and turn off **Auto-generate Chat Titles**. The update does not take back what
was already sent.

Turning a voice message into text is a separate setting on the same screen. It
still uses OpenRouter by default in all versions. Choose a model from another
provider there, or turn it off.

## Backup and restore

**Update the app first.** Restore only in version 1.5.255 or later, and update
without uninstalling the app. In older versions a restore can turn **Auto-delete
Old Chats** on again, and it can fail or lose chats. If the update is not
available to you yet, wait for it. If you cannot wait, write to us at
https://unboundchat.net/support/ before restoring or reopening. See the entries
"After a restore, older versions can delete old chats" and "Restoring a backup
can fail or lose chats in older versions".

**Before you restore.** A restore replaces the chats on your device. Copy every
backup you need out of all folders and connected storage UnboundChat uses: it
deletes its oldest backups there. Its buttons copy only the newest local backup;
take remote ones from their storage. If you cannot get a copy, write to us
before you make a new backup or restore. If you need to keep changes made since
that backup, check **Backup Targets** (by default also a connected Google
Drive), make a new backup, and copy that exact file too. Check that you know the
password (**Security Key** in the app) of each encrypted backup, also the new
one. If you do not, or cannot copy the new file, do not restore: write to us.

**If "Restore Complete" already appeared in an older version.** The update does
not protect a restore that you made before it. If you already reopened the app
and auto-delete may be on from the backup or Cloud Sync, turn it off at once
(Settings → Data; on a phone, Settings → Advanced Settings → Data). If you
cannot reach that setting, close the app completely (see below). Write to us
either way. If "Restore Complete" is still open, press **OK**, then press
**Cancel** if the app asks about Cloud Sync. If the app stays open, close it
completely. If auto-delete may be on, or chats are missing, keep the app closed
and the backup file safe, and write to us. Otherwise, copy the backup file as
above without opening the app. If you cannot save that copy without the app,
keep it closed and write to us. Then update an older version; if you cannot
update, keep the app closed and write to us. Then open it and check the settings
that came back, such as **Automatic Backups** and, in some versions, diagnostics
(**Help Improve UnboundChat**, see the [privacy
policy](https://unboundchat.net/privacy/)).

**If a restore fails or the account does not open.** Do not uninstall the app,
clear its data, sign out, or restore again yet. Keep a separate copy of the
backup file. Close the app completely: on a computer, choose **Quit** from its
tray or menu bar icon, if shown; on Android, press **Force stop** in the system
settings under Apps. If the app says that it is still working, choose **Stop and
quit** and wait until it has closed. If you cannot save that copy without
reopening the app, keep it closed and write to us. If auto-delete may be on from
the backup or Cloud Sync, write to us before you open the app, also where an
entry below tells you to open it. Otherwise, update an older version; if you
cannot yet, keep the app closed, and wait or write to us. Then follow the entry
that fits.

### After "Start fresh", older versions delete your earlier backups

**What happens.** When the app cannot open your data, it can offer **Start
fresh**. It then opens empty. If automatic backups are on, it can go on making
them. In version 1.5.255 and earlier, the automatic cleanup counts these new
backups together with your earlier ones and deletes the oldest, also in
connected storage. After a few new backups, all the earlier ones can be gone.
They can be the only copy of your previous chats.

Version 1.5.256 has a fix: its automatic cleanup is made to keep the backups
from before **Start fresh**, also if you pressed it in an older version. We
tested this with a folder on the computer and with S3 storage, but not with
Google Drive. Still keep a copy of every important backup in another place that
UnboundChat does not use.

**What to do.** Update the app to version 1.5.256 or later before you press
**Start fresh**. If that version is not available to you yet, do not press
**Start fresh**: keep the app closed, and wait or write to us. If you already
pressed it in an older version, go in this order:

1. Close the app completely: on a computer, choose **Quit** from its tray or
   menu bar icon, if shown; on Android, press **Force stop** in the system
   settings under Apps. If the app says that it is still working, choose **Stop
   and quit** and wait until it has closed. Do not open it again before step 3
   is done. While an older version is open, its next backup can delete your last
   earlier one.
2. Copy your earlier backups out of all folders and connected storage that
   UnboundChat uses. If you cannot do this without the app, keep it closed and
   write to us.
3. Update the app to version 1.5.256 or later. Then you can open it.

### After a restore, older versions can delete old chats

**What happens.** In version 1.5.254 and earlier, a restore also brings back
the setting **Auto-delete Old Chats** from the backup. If it was on when the
backup was made, the app deletes chats that have had no messages for longer than
the period in that setting. This can happen a few seconds after the restore,
even while the app still shows "Restore Complete". Version 1.5.255 has a fix. A
restore no longer changes the setting on your device. If the setting is on, the
automatic cleanup first waits for one full period after the restore; a wrong
clock on the device can make that wait shorter. On a new device the setting
stays off until you turn it on or Cloud Sync brings it.

**What is still open.** Your other devices do not know about the restore. If you
use Cloud Sync and the setting is on, another device can delete the restored old
chats earlier. The deletion then reaches the cloud and all your devices. The
wait can also be missing after a restore that an older version did not finish:
if that version stopped in the middle of a restore and you then updated, old
chats can be deleted at once when the setting is on.

**Your chats.** Deleted chats that were in the backup are still in the backup
file.

**What to do.** Update the app to version 1.5.255 without uninstalling it, and
only then restore. The update does not protect a restore that you made before
it: if the setting is on, turn it off. If you use Cloud Sync, turn the setting
off on all your devices before you restore. If chats are missing after a
restore, keep the backup file and write to us.

### Restoring a backup can fail or lose chats in older versions

**What happens.** In version 1.5.253 and earlier, a restore often fails for
people with a trial or Pro. The app can even say that it worked when it did not.
If a restore is interrupted, for example because the app is closed, it can also
delete the chats you had before. Version 1.5.254 has a fix for both. When we
closed the app in the middle of a restore in that version, it then opened with
either all the previous chats or all the chats from the backup. In our Linux
tests with a trial or Pro, without a failure caused on purpose, more than half
of the restores failed in version 1.5.253, and none of 106 failed in version
1.5.254. A failure in one of the last steps can still keep the account closed;
see the next entry.

**Your chats.** After such a restore the app may open the chats from the backup,
even if it said that the restore failed or that nothing was deleted. Chats that
were only among your previous ones are then lost, unless you have another
backup. If your previous chats come back instead, their attachments may be
missing.

**What to do.** Restore a backup only in version 1.5.255 or later. If you have
an earlier version, first save the copies described above. Then update the app
without uninstalling it, and only then restore. If the update is not available
to you yet, wait for it. If chats are missing after a restore, keep the backup
file and write to us.

### An account may stay closed after a restore

**What happens.** One of the last steps of a restore fails. For example, the
device's secure storage does not answer, or another program removes the restored
file right after it was written. The app then shows "UnboundChat couldn't start"
and does not open the account. This can also happen after the app said "Restore
Complete", if the storage refuses the last cleanup and still refuses it at the
next start. In our test, that account opened again once the storage worked. But
in 6 of 14 storage failures that we caused with the code of version 1.5.254, the
account stayed closed even after two restarts. This happens in version 1.5.254
and earlier. We have seen it only when we caused the failure on purpose.

Version 1.5.255 has a fix for these causes. After the next start, the
account opens with either all the previous chats and attachments or all those
from the backup. It still stays closed, and nothing is deleted, if the app
cannot tell which chats are the right ones, for example when the restored file
is damaged and the previous chats are no longer complete, or when it finds an
unknown file among the old attachments.

**Who is affected.** People who restore a backup while signed in. It can also
happen to guests: in our tests, a guest's chats did not open after "Restore
Complete" while the storage refused the last cleanup, and opened again once it
worked.

**Your chats.** In most of our tests the chats from the backup, the chats from
before the restore, or both were still on the device, but the app did not open
them. Which ones remain depends on the step that failed. In one test of version
1.5.253, the restored file became empty right after it was written. Then neither
the chats from the backup nor the previous ones were left on the device, but the
screen still said "Nothing has been deleted". In such a case your backup file is
the last copy, so save it elsewhere before you restore.

**What to do.** Make sure that you have the copy of the backup file, and close
the app completely, both as described above. If you restored the backup in
version 1.5.253 or earlier, now update the app without uninstalling it, and do
not open the old version first. Then open the app. If the account stays closed,
write to us. We do not have a tested way to open it yet. Do not uninstall the
app or clear its data, because that can delete the chats that are still there.

### A second restore after a failed one can delete chats

**What happens.** You restore a backup while signed in, the device's secure
storage stops answering, and the restore ends with an error. The account is then
signed out, and you restore a backup as a guest or in another account without
closing the app in between. The app can then delete the copy that it kept of the
first account's previous chats. This can happen in version 1.5.256 and earlier,
and there is no fix yet. We found this in the code and have not seen it happen.

**Your chats.** The first account then opens with the chats from the backup.
Chats that were only among its previous ones are lost, unless you have another
backup.

**What to do.** After an error in a restore, make sure that you have the copy of
the backup file, and close the app completely, both as described above. If the
restore failed in version 1.5.253 or earlier, now update the app without
uninstalling it, and do not open the old version first. Open the app again
before you sign out or start another restore. Do this even if **Try again**
brought your previous chats back, because the app can refuse a new restore until
then. In our tests of such a failure, the previous chats were back after the
restart. If the very last step failed, the app can open the chats from the
backup instead. If chats are missing, keep the backup file and write to us.

### On Windows, another program can stop a restore

**What happens.** During a restore, another program keeps the file with your
chats open and also blocks its deletion. The app then shows "UnboundChat
couldn't start". This happens in version 1.5.256 and earlier, and there is no
fix yet.

**Your chats.** In our 6 tests of this case in version 1.5.254, the previous
chats were back after the app was opened again. In both tests in version
1.5.253, the app opened the chats from the backup instead.

**What to do.** Close the app completely, as described above. If you know which
program uses the file, close it too. If this happened in version 1.5.253 or
earlier, update the app without uninstalling it before you open it. Then open
the app again. If chats are missing, keep the backup file and write to us.

## Android

### Sometimes the app does not respond right after start

**What happens.** On a busy device, Android may say that the app is not
responding while it starts. In our emulator test under heavy load this happened
in 3 of 20 starts, and in none of 30 starts without load. We have not measured
it on real phones.

**What to do.** Close the app and start it again. In our tests the next start
was normal.

## Windows

### Windows records a crash when you close the window

**What happens.** The app closes, but the Windows event log gets an entry about
a crash in `coremessaging.dll`. We saw it on every close on one test computer.
We do not know the cause, or whether it happens on every computer.

**Your chats.** We found no lost data.

**What to do.** Nothing. You can ignore the entry.

## Only in builds from this source

These do not affect the published apps.

### Browser tools and code running do not work on Linux

**What happens.** On Linux, the agent's browser, the code it runs and its
reading of text from PDF files all use a separate browser runtime with a patched
Chromium. That runtime is not in this source. A debug build starts without it,
but these tools fail. A release build stops with an error.

On Android, Windows, iOS and macOS the app runs code in the system's own web
view, so it does not need this runtime.

**What to do.** Use the app without these tools, or prepare the runtime from
[its instructions](tool/linux/README_browser_runtime.md). That includes building
Chromium yourself.

### `owned_runtime.wasm` is missing

**What happens.** The source of a small JavaScript engine is in
`tool/agent_code/quickjs_wasm`, but the compiled file is not. The app does not
use it at the moment, so chats and the agent are not affected. Only the tests of
that engine need it.

**What to do.** Nothing, or build it with
[these steps](tool/agent_code/quickjs_wasm/BUILDING.md).

### Some tests cannot run

**What happens.** Some tests need our deployment files or build tools, which are
not in this source. They cannot check anything without them.

**What to do.** Run the commands in [`CONTRIBUTING.md`](CONTRIBUTING.md) and the
tests for the code you change, not the full suite.

### Account deletion needs a relay

**What happens.** On your own Supabase project, `delete-user` refuses every new
deletion with `MISSING_HERMES_PURGE_CONFIG` unless your own relay is configured.

**What to do.** Do not offer accounts to other people before you have a way to
delete them. See [your own Supabase project](docs/building.md#your-own-supabase-project).

### There is no sign-in, sync or purchase

**What happens.** Sign-in and sync show **Not configured**. Purchases, the Tip
Jar and free requests paid by us are off.

**What to do.** This is expected. A build from this source does not use our
servers. [Your own Supabase project](docs/building.md#your-own-supabase-project)
says what exists for running your own.
