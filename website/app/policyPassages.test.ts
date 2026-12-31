// SPDX-License-Identifier: MIT
// Policy statements that follow the app, relay and database code (#3284).
// A rule passes only when one sentence of its own section meets every pattern,
// so a 30 or a 210 elsewhere on the page cannot satisfy it.
import { describe, expect, test } from 'bun:test';
import { readdirSync, readFileSync } from 'node:fs';

type Rule = { name: string; all: RegExp[] };

const oldSetting =
  'An "on" saved by a version that never asked or restored from a backup cannot turn reports on.';

// Turning the reports off was a paid feature in some of these versions, so a
// page that names the switch must name the exception too.
const freePlan =
  'On the free plan, some versions before 1.5.50 cannot turn them off; update the app first';

const rules: Record<string, Rule[]> = {
  '1. Stored on Your Device by Default': [
    { name: 'versions the policy describes', all: [/describes app versions 1\.5\.249 and later/] },
    { name: 'free plan opt-out', all: [/Before 1\.5\.50/, /could not be turned off on the free plan/, /leave crash reports on/] },
    { name: 'installation identifier in old backups', all: [/Before 1\.5\.199/, /copy the installation identifier/] },
    { name: 'diagrams without a question', all: [/Before 1\.5\.227/, /mermaid\.ink/, /without asking/] },
    { name: 'log text on by default', all: [/Before 1\.5\.249/, /turn on the log text by default/] },
    { name: 'advice to update', all: [/older version, please update/] },
  ],
  '2. Your Own Agent: Simple Mode and Encrypted Mode': [
    { name: 'device codes keep a value made from the address', all: [/value made from your exact IP address/, /attempt times/] },
    { name: 'address limits by relay version', all: [/Depending on the relay version in use/, /plain hash or a hash made with a secret key/] },
    { name: 'the connection carries either value', all: [/^An open Encrypted mode connection can carry the same value/] },
    { name: 'no raw address', all: [/Neither version stores the IP address itself/] },
  ],
  '3. Using Agents Without an Account': [
    { name: 'guest links and device codes are separate', all: [/short code/, /separate limits/, /section 2/] },
  ],
  '5. AI Requests and API Keys': [
    { name: 'direct search recipients', all: [/search query directly/, /Exa by default/, /Parallel or DuckDuckGo/] },
    { name: 'search service sees the address', all: [/each search service that is used receives/, /query and your IP address/] },
    { name: 'a second service can get the same query', all: [/same query to a second service/, /both can receive it/, /Exa and Parallel/, /finds nothing/] },
    { name: 'Bing only follows DuckDuckGo', all: [/Bing is used only after a failed DuckDuckGo search/] },
    { name: 'Parallel session identifier', all: [/Parallel also receives a random search-session identifier/, /link several of your searches/] },
    { name: 'search images load by default', all: [/search results from an AI provider include images/, /by default/] },
    { name: 'image hosts see the address', all: [/host those images/, /IP address/] },
    { name: 'diagram waits for a choice', all: [/waits until you choose/, /Show diagram/] },
    { name: 'diagram text goes to mermaid.ink', all: [/text of that diagram to mermaid\.ink/, /IP address/] },
    { name: 'one choice covers later sends of a diagram', all: [/until the app session ends/, /send it again without asking/] },
    { name: 'free-tier admission record', all: [/hash of that token/, /installation identifier/, /client bucket/, /issued and last used/] },
    { name: 'free-tier label uses only the address', all: [/server-keyed client bucket derived from your network address,/] },
    { name: 'free tier shares the installation identifier', all: [/same installation identifier that remote diagnostics use/] },
  ],
  '6. Optional Accounts and Cloud Sync': [
    { name: 'phrase password also makes the sync key', all: [/derives a password from the phrase/, /sends it to our sign-in service/, /makes the sync key from it/] },
    { name: 'what protection from us depends on', all: [/protection of synced content from us/, /depends on the sign-in service not recording that password/] },
    { name: 'a separate passphrase has no such limit', all: [/separate encryption passphrase does not have this limit/] },
    { name: 'cost records are not encrypted', all: [/^Usage-cost records are different/, /without this encryption/] },
    { name: 'cost records outlive a chat', all: [/Deleting a chat does not delete its usage-cost records/, /wiping cloud data or deleting the account/] },
    { name: 'list of devices with their names', all: [/list of your devices/, /device name/, /computer name/, /last active/] },
    { name: 'encrypted sync content', all: [/Cloud Sync also encrypts folders, projects/, /chat preferences and read status/, /citations, tool calls and results/, /memories, completed agent runs and steps/, /tasks, skills and their files, and personas on your device/] },
    { name: 'readable sync metadata', all: [/Record IDs, times, revisions, deletion flags/, /some links between records remain readable/] },
    { name: 'standalone workspace files ignore the attachment switch', all: [/^Cloud Sync uploads standalone workspace files up to 25 MiB/, /including images/, /even when Sync Attachments is off/] },
    { name: 'larger files are not added to a workspace', all: [/^The app does not add larger files to a workspace/, /kept from older versions stay on the device/] },
    { name: 'attachments follow the switch', all: [/^Chat attachments sync when Sync Attachments is on$/] },
    { name: 'a running sync can outlive the attachment switch', all: [/^After you turn it off, a sync that is already running can still upload attachments$/] },
    { name: 'format upgrade moves stored attachments', all: [/^When the encryption format of your synced data is upgraded/, /already in the cloud and upload them again/, /even when Sync Attachments is off on that device/] },
    { name: 'encrypted workspace metadata', all: [/Workspace metadata and extracted text are encrypted too/] },
    { name: 'synced files go to Backblaze', all: [/Optional attachments and the files in your Home, chat and project workspaces/, /Backblaze \(B2\), our storage provider for synced files/, /IP address/, /encrypted size/, /account identifier/] },
    { name: 'readable record of an attachment', all: [/^Supabase keeps a record of each attachment/, /size/, /storage path/, /identifiers of your account and the message are readable/] },
    { name: 'older attachments at Supabase', all: [/attachments from older app versions/, /stored at Supabase itself/] },
    { name: 'contents of a cost record', all: [/model id/, /cost/, /token counts/, /short hash made from the API key/] },
  ],
  '7. Backups and Connected Services': [
    { name: 'permission stays local', all: [/Permission to send reports stays on the device where you agreed/] },
    { name: 'a saved no wins on restore', all: [/newer app version restores/, /"off"/, /always wins/] },
    { name: 'no answer changes nothing', all: [/backup without a saved choice changes nothing/] },
    { name: 'restore in released versions', all: [/Published versions 1\.5\.249 to 1\.5\.254/, /setting from the backup/, /default, which is on/] },
  ],
  '8. App Diagnostics': [
    { name: 'newer versions ask', all: [/Newer app versions ask/, /usage statistics and crash reports/] },
    { name: 'off without an answer', all: [/stay off until you answer/, /choose not to send/, /cannot read/] },
    { name: 'old settings cannot enable reports', all: [/version that never asked/, /restored from a backup/, /cannot turn reports on/] },
    { name: 'a saved off is kept', all: [/A saved "off" stays off/] },
    { name: 'the app saved on by itself', all: [/before 1\.5\.50 saved "on" by themselves/, /free plan/] },
    { name: 'ask about an automatic yes', all: [/cannot tell this from your own choice/, /asks again/, /keeps reports off until you agree/] },
    { name: 'off means nothing new', all: [/When you turn remote diagnostics off, newer app versions create and send no further usage statistics or crash reports$/] },
    { name: 'older reports can still arrive', all: [/^Reports created before you turned them off can still arrive/] },
    { name: 'one last session message', all: [/^Published versions 1\.5\.254 and earlier still send Sentry one last technical message/, /session has ended/] },
    { name: 'contents of the last message', all: [/installation identifier/, /session identifier/, /app version/, /when the session started/, /how long it lasted/, /number of errors/, /no chats/] },
    { name: 'the promise to stop names the last message', all: [/^Turning remote diagnostics off stops/, /except the one last message of older versions described above/] },
    { name: 'the setting covers only the reports', all: [/does not control requests that a feature needs/, /free tier/] },
    { name: 'first reply event', all: [/first part of a reply/, /provider label/, /waiting time/, /prompt size/, /tool calls/] },
    { name: 'session identifier comes from the time', all: [/app-session identifier made from the time the session started/] },
    { name: 'model id in chat events', all: [/chats and other AI requests/, /failed ones/, /model id/] },
    { name: 'cleanup rules in use', all: [/cleanup rules since November 2026/] },
    { name: 'on by default in released versions', all: [/In those versions/, /on by default until you turn them off/] },
    { name: 'a default is not an answer', all: [/only that default was in use/, /asks after the update/, /reports stay off until you answer/] },
    { name: 'a crash before the shutdown ends', all: [/crash before reporting has fully shut down may still be sent/] },
    { name: 'restored no needs a restart', all: [/restored backup turns them off/, /next time the app starts/] },
    { name: 'daily usage counters', all: [/daily sessions/, /time spent/, /messages sent/, /features used/] },
    { name: 'limited settings snapshot', all: [/limited settings snapshot/, /once per app session/] },
    { name: 'snapshot exclusions', all: [/designed to exclude/, /names/, /addresses/, /contents/, /credentials/] },
    { name: 'native crash reports', all: [/Sentry library/, /native crash/, /device details/] },
    { name: 'older crash reports can hold memory', all: [/^In published versions 1\.5\.254 and earlier, a crash report from Windows or Linux can also contain data from the app's memory/, /user name, folder names, or other settings of your computer/] },
    { name: 'older Windows versions can send a crash after the switch', all: [/^On Windows, if the app crashes after you turn the reports off and before you close it, that report can still be sent$/] },
    { name: 'session records only in older versions', all: [/^In published versions 1\.5\.254 and earlier it also sends a record of when app sessions start and end$/] },
    { name: 'crash report may include error text', all: [/crash report/, /may still include/, /text from the error/] },
    { name: 'log target starts at server receipt', all: [/log events/, /30-day target/, /server receives/] },
    { name: 'log cleanup can be late or early', all: [/storage/, /pressure/, /sooner/] },
    { name: 'usage cutoff', all: [/usage counters/, /feature counts/, /milestones/, /210 UTC days/] },
    { name: 'periods are targets', all: [/targets/, /not exact deletion times/] },
  ],
  '9. Website and Support': [
    { name: 'log text is off by default', all: [/Also attach log text/, /optional bounded diagnostic-log/, /off unless you turn it on/] },
    { name: 'identifiers with reports on', all: [/remote diagnostics are on/, /installation and app-session identifiers/] },
    { name: 'attached log text can hold the session', all: [/If they are off/, /log text that you attach can still contain the app-session identifier/] },
    { name: 'reports are saved in our database', all: [/tries to save a copy/, /Supabase database/] },
    { name: 'without a confirmation a report can be in both places', all: [/do not get confirmation that it was saved/, /only in the inbox or in both places/] },
    { name: 'contents of the saved copy', all: [/copy contains the message as sent/, /reply address/, /log text you attached/, /identifiers/] },
  ],
  '11. Retention and Deletion': [
    { name: 'support email and database copy differ', all: [/native support report was also saved in our database/, /365 days/, /30 days after we close/] },
    { name: 'diagnostic targets', all: [/diagnostics follow the targets/, /30 days/, /210 days/, /section 8/] },
    { name: 'Sentry has its own schedule', all: [/Crash reports at Sentry/, /Sentry plan/] },
    { name: 'encrypted copies outlive a deleted chat', all: [/Encrypted copies can wait on our mailbox/, /received or expire/] },
    { name: 'removal depends on the device', all: [/In Encrypted mode, the owner device also asks our server to delete the mailbox/] },
  ],
  '14. Legal Bases (EEA and UK)': [
    { name: 'consent in newer versions', all: [/consent/, /remote diagnostics when you chose to send them/, /newer app version/] },
    { name: 'released versions are not consent', all: [/basis for remote diagnostics in published versions 1\.5\.254 and earlier/] },
  ],
};

const exactDeletion =
  /\b(?:deleted|removed|erased|purged)\s+(?:exactly\s+)?(?:after|within|in)\s+(?:exactly\s+)?(?:30|210)\b/i;

function source(relativePath: string): string {
  return readFileSync(new URL(relativePath, import.meta.url), 'utf8');
}

function plain(jsx: string): string {
  return jsx
    .replace(/\{' '\}/g, ' ')
    .replace(/<[^>]*>/g, ' ')
    .replace(/&apos;/g, "'")
    .replace(/&quot;/g, '"')
    .replace(/&amp;/g, '&')
    .replace(/\s+/g, ' ')
    .trim();
}

/** The text of one numbered section. Fails when its heading is not unique. */
function passage(page: string, heading: string): string {
  const parts = page.split(heading);
  if (parts.length !== 2) throw new Error(`Expected one heading: ${heading}`);
  const end = parts[1].indexOf('</section>');
  if (end < 0) throw new Error(`Unclosed section: ${heading}`);
  return plain(parts[1].slice(0, end));
}

/** Names of the rules that no single sentence of the text satisfies. */
function missing(list: Rule[], text: string): string[] {
  const sentences = text.split('. ');
  return list
    .filter(({ all }) => !sentences.some((sentence) => all.every((pattern) => pattern.test(sentence))))
    .map(({ name }) => name);
}

describe('policy statements follow the code', () => {
  const privacy = source('./privacy/page.tsx');

  for (const [heading, list] of Object.entries(rules)) {
    test(`section ${heading}`, () => {
      expect(missing(list, passage(privacy, heading))).toEqual([]);
    });
  }

  test('every promise to ask first covers old settings and backups', () => {
    for (const path of [
      './privacy/page.tsx',
      './data-deletion/page.tsx',
      './security/page.tsx',
      '../components/Privacy.tsx',
    ]) {
      const text = plain(source(path));
      const promises = text.match(/Newer app versions ask/g) ?? [];
      expect({ path, promises: promises.length }).toEqual({ path, promises: 1 });
      const following = text.slice(text.indexOf('Newer app versions ask'));
      expect(following.slice(0, 450)).toContain(oldSetting);
      if (path === './data-deletion/page.tsx') {
        expect(following).toContain('before 1.5.50 could not turn them off on the free plan');
      } else {
        expect(text).toContain(freePlan);
      }
      expect(text).not.toContain('random app-session');
      // The choice covers these reports only; other features still send data.
      expect(text).not.toMatch(/sends? nothing until/i);
      expect(text).not.toMatch(/nothing was saved/i);
    }
  });

  test('every version boundary names the last release without the question', () => {
    // 1.5.254 is 1.5.253 plus the restore repairs (#3491, #3502). It has neither
    // the question about diagnostics nor the fix for sign-in with 12 words.
    const boundary = '1.5.254';
    const mentions = {
      './privacy/page.tsx': 8,
      './data-deletion/page.tsx': 2,
      './security/page.tsx': 3,
      '../components/Privacy.tsx': 2,
    };
    for (const [path, count] of Object.entries(mentions)) {
      // 1.5.249 starts the range that the policy describes.
      const versions = plain(source(path)).match(/\b1\.5\.2[5-9]\d\b/g);
      expect({ path, versions }).toEqual({ path, versions: Array(count).fill(boundary) });
      // An app built from this source has the same number but asks first.
      const published = plain(source(path)).match(/published versions (?:after |1\.5\.249 to )?1\.5\.254/gi);
      expect({ path, published: published?.length }).toEqual({ path, published: count });
    }
    expect(plain(privacy)).toContain(`"Newer app versions" means published versions after ${boundary}, and an app built from the source code we publish. An app built without a server of its own has no remote diagnostics and does not ask.`);
  });

  // Version 1.5.255 stopped the last session message and, on Windows and Linux, the
  // native crash collector. What the older ones do stays true for whoever runs them.
  test('every page about turning reports off names what older versions still send', () => {
    for (const path of ['./privacy/page.tsx', './data-deletion/page.tsx', './security/page.tsx']) {
      const text = plain(source(path));
      expect(text).toMatch(/Published versions 1\.5\.254 and earlier (?:then )?still send (?:Sentry )?one last technical message/);
      expect(text).toMatch(/crash reports? from Windows (?:and|or) Linux can (?:also )?contain data from the app's memory/);
    }
  });

  test('the known issues name the right version at every place, in order', () => {
    const issues = source('../../KNOWN_ISSUES.md');
    // The page names app versions, never a package number such as 1.5.256.0.
    expect(issues).not.toMatch(/\b\d+(?:\.\d+){3}/);
    const appVersion = /\b1\.5\.\d+\b/g;
    const versions = (heading: string) => {
      const parts = issues.split(heading.startsWith('## ') ? `\n${heading}\n` : `### ${heading}\n`);
      expect({ heading, found: parts.length - 1 }).toEqual({ heading, found: 1 });
      return parts[1].split(/^##/m)[0].match(appVersion);
    };
    const expected = {
      'An account with 12 words may not start to sync by itself': ['1.5.255', '1.5.256'],
      'A new device may ask for a passphrase you never made': ['1.5.254', '1.5.255'],
      'Sometimes the app does not open after you sign out': ['1.5.254', '1.5.255'],
      'After you sign in, new chats may not sync until you restart the app': ['1.5.254', '1.5.255'],
      'Older versions can send your first message to OpenRouter to name the chat': ['1.5.254', '1.5.255'],
      // The section starts with the version that is safe to restore in.
      '## Backup and restore': ['1.5.255'],
      // The last version that does it, the fix, and twice the version to update to.
      'After "Start fresh", older versions delete your earlier backups':
        ['1.5.255', '1.5.256', '1.5.256', '1.5.256'],
      // The last version that does it, the fix, and the advice to update first.
      'After a restore, older versions can delete old chats': ['1.5.254', '1.5.255', '1.5.255'],
      // 1.5.254 repaired these restores; the advice names 1.5.255 because of auto-delete.
      'Restoring a backup can fail or lose chats in older versions':
        ['1.5.253', '1.5.254', '1.5.253', '1.5.254', '1.5.255'],
      // The first 1.5.253 names the test in which no chats were left. The last
      // one of these entries says who updates before the app is opened again.
      'An account may stay closed after a restore': ['1.5.254', '1.5.254', '1.5.255', '1.5.253', '1.5.253'],
      'A second restore after a failed one can delete chats': ['1.5.256', '1.5.253'],
      'On Windows, another program can stop a restore': ['1.5.256', '1.5.254', '1.5.253', '1.5.253'],
    };
    for (const [heading, list] of Object.entries(expected)) {
      expect({ heading, versions: versions(heading) }).toEqual({ heading, versions: list });
    }
    expect(issues.match(appVersion)).toEqual(Object.values(expected).flat());
  });

  test('the terms leave the MIT rights to the source code alone', () => {
    const terms = source('./terms/page.tsx');
    expect(plain(terms)).not.toMatch(/reverse[- ]engineer|decompil|disassembl/i);
    expect(
      missing(
        [
          { name: 'rights', all: [/use, change, and redistribute the source code/, /MIT License, and apps you build from it/] },
          { name: 'scope', all: [/Nothing in these Terms limits those rights/, /cover the apps we publish and our services/] },
          { name: 'name and marks', all: [/name, logo, and app icon remain ours/, /TRADEMARKS\.md/] },
        ],
        passage(terms, '7. Intellectual Property'),
      ),
    ).toEqual([]);
  });

  // These two answers are pinned word for word: they say what the server and the
  // released apps do, and a small change of wording can make them untrue. Before
  // changing one, check it against the two migrations of 25 December 2026 and the
  // sync queue of the released version.
  test('the policy names the records behind the Cloud Sync limit and the first Google sign-in', () => {
    const section = plain(passage(source('./privacy/page.tsx'), '6. Optional Accounts and Cloud Sync'));
    const start = section.indexOf('For the Cloud Sync limit');
    expect(section.slice(start, section.indexOf(' The exact profile', start))).toBe(
      'For the Cloud Sync limit, we store running size totals for your account. ' +
        'They cover your synced records and files, and can also include edits and unfinished uploads. ' +
        'When Google sign-in is first added to an account you already have, it replaces your earlier ' +
        'password, second factor, and other sign-ins, and we store the time. ' +
        'For one minute it blocks older sign-ins and a change of password, email, or phone. ' +
        'We delete it when a later sign-in of this kind clears old entries, ' +
        'and both records at the latest with your account.',
    );
  });

  test('support names the Cloud Sync limits that the server enforces', () => {
    const migration = source('../../supabase/migrations/20261225100000_sync_storage_limits.sql');
    const limits = migration.match(/\(max_bytes, max_file_bytes\)\s+VALUES \((\d+), (\d+)\)/);
    if (!limits) throw new Error('No limits in the migration');
    const support = plain(source('./support/page.tsx'));
    const start = support.indexOf('Open Settings → Advanced Settings → Data → Cloud Sync');
    expect(support.slice(start, support.indexOf(' ), },', start))).toBe(
      'Open Settings → Advanced Settings → Data → Cloud Sync (on desktop, Settings → Data → Cloud Sync) ' +
        'and sign in with email, Google, Apple on supported devices, or a recovery-phrase account. ' +
        'Email and provider accounts use the same separate sync passphrase on each device; ' +
        'recovery-phrase accounts derive their sync-key inputs from the phrase. ' +
        'Sync is optional; stored chats and settings remain available locally without it. ' +
        `Each account has a limit of ${Number(limits[1]) / 1024 ** 3} GiB for chats and other records ` +
        `and ${Number(limits[2]) / 1e9} GB for files. ` +
        'Edits and interrupted uploads can count too. ' +
        'If a limit is reached, what is in the cloud stays there and can still be downloaded, ' +
        'and changes that need more room wait on your device. ' +
        // On 1.5.254 a refused upload can hold back a deletion behind it, so none is promised.
        'Contact us if that happens.',
    );
  });

  test('no page promises end-to-end encryption for Cloud Sync', () => {
    // A recovery-phrase account sends the password that also makes its sync
    // key, so the promise would be wrong for those accounts.
    const files = ['app', 'components'].flatMap((folder) =>
      readdirSync(new URL(`../${folder}/`, import.meta.url), { recursive: true, encoding: 'utf8' })
        .filter((file) => file.endsWith('.tsx'))
        .map((file) => `../${folder}/${file}`),
    );
    expect(files.length).toBeGreaterThan(20);
    const claim = /end-to-end[^.]{0,80}\bsync|\bsync[^.]{0,80}end-to-end/i;
    expect(files.filter((file) => claim.test(plain(source(file))))).toEqual([]);
    expect('End-to-end encrypted sync of ordinary chats').toMatch(claim);

    const security = plain(source('./security/page.tsx'));
    expect(security).toContain('depends on our sign-in service not recording that password');
    expect(security).not.toContain('you hold the key');
    expect(plain(source('./support/page.tsx'))).toContain('Recovery-phrase accounts have one limit');
    expect(source('../components/Privacy.tsx')).toContain('Recovery-phrase accounts have one limit');
  });

  test('every page that describes sync names the readable cost records', () => {
    for (const path of ['./privacy/page.tsx', './security/page.tsx', '../components/Privacy.tsx']) {
      expect(plain(source(path))).toMatch(/Usage-cost records[^.]*(?:without this encryption|not encrypted this way|are different)/);
    }
  });

  test('withdrawn claims stay out of every page', () => {
    const summary = source('../components/Privacy.tsx');
    const deletion = plain(source('./data-deletion/page.tsx'));
    const security = plain(source('./security/page.tsx'));
    expect(passage(privacy, '8. App Diagnostics')).not.toMatch(exactDeletion);
    expect(deletion).not.toMatch(exactDeletion);
    expect(privacy).not.toContain('Remote diagnostics are enabled by default');
    expect(privacy).not.toContain('user-agent information');
    expect(security).not.toContain('• Raw exception messages');
    for (const text of [plain(privacy), security, plain(summary), deletion]) {
      for (const claim of [
        /encrypted before it ever leaves/,
        /What we NEVER log/,
        /reports never include/,
        /only encrypted data/,
        /also deletes it from our servers/,
        /anonymous account/i,
        /fully anonymous/,
        /stops future remote sends/,
      ]) {
        expect(text).not.toMatch(claim);
      }
    }
    expect(security).toContain('A crash report may still include some text from the error.');
    expect(summary).toContain('Newer app versions ask first');
    expect(summary).toContain('A crash report may include some text from an error.');
  });

  test('every direct recipient has a provider entry', () => {
    const providers = privacy.slice(0, privacy.indexOf('] as const'));
    for (const name of ['Exa', 'Parallel', 'DuckDuckGo', 'Microsoft (Bing search)', 'mermaid.ink']) {
      expect(providers).toContain(name);
    }
  });

  test('a number in another section does not satisfy section 8', () => {
    const list = rules['8. App Diagnostics'];
    const page =
      '<section><h2>8. App Diagnostics</h2><p>Structured events are deleted after 30 days.</p></section>' +
      '<section><h2>11. Retention</h2><p>Usage counters, feature counts, and milestones: 210 UTC days.</p></section>';
    const text = passage(page, '8. App Diagnostics');
    expect(missing(list, text)).toEqual(list.map(({ name }) => name));
    expect(text).toMatch(exactDeletion);
  });
});
