// SPDX-License-Identifier: MIT
import type { Metadata } from 'next';
import Image from 'next/image';
import Link from 'next/link';
import CopyCommand from './CopyCommand';
import { CONNECTOR_VERSION } from '@/lib/connectorRelease';
import './connector.css';

export const metadata: Metadata = {
  title: 'Connect your Hermes to UnboundChat · Unbound Connector',
  description: 'Chat with your own Hermes agent from the UnboundChat app, end-to-end encrypted. One command from the app installs and pairs Unbound Connector.',
};

export default function ConnectorPage() {
  return <div className="connector-page">
<Link className="skip-link" href="#main">Skip to content</Link>

<header className="site-header">
  <div className="bar">
    <Link className="brand" href="/" aria-label="UnboundChat home"><Image src="/logo.svg" alt="" width={34} height={34} /><span>UnboundChat</span></Link>
    <nav aria-label="Main">
      <Link href="/#agent">Agent</Link>
      <Link href="/#privacy">Privacy</Link>
      <Link href="/support/">Support</Link>
    </nav>
    <Link className="cta" href="/#download">Get the app</Link>
  </div>
</header>

<main id="main">
  <div className="hero">
    <div className="pixel-field" aria-hidden="true"></div>
    <div className="glow" aria-hidden="true"></div>
    <div className="wrap">
      <p className="eyebrow" style={{ color: "var(--ember)" }}>Unbound Connector · {CONNECTOR_VERSION}</p>
      <h1 className="font-display">Chat with <em>your own</em> Hermes.</h1>
      <p className="lead">Unbound Connector runs next to Hermes on your server and links it to the UnboundChat app. Messages are end-to-end encrypted between your phone and your server. Setup is one command, and the app gives it to you.</p>
      <ul className="facts">
        <li><span className="diamond" aria-hidden="true"></span>About 2 minutes</li>
        <li><span className="diamond" aria-hidden="true"></span>Linux x64 or arm64 with systemd</li>
        <li><span className="diamond" aria-hidden="true"></span>Hermes or OpenClaw</li>
        <li><span className="diamond" aria-hidden="true"></span>Updates itself</li>
      </ul>
      <div className="route" role="img" aria-label="Your phone talks to Unbound Connector on your server, end-to-end encrypted. The connector talks to Hermes on the same server.">
        <div className="node"><div className="k">Your phone</div><div className="v">UnboundChat app</div></div>
        <div className="link" aria-hidden="true"><span className="line"></span>encrypted</div>
        <div className="node"><div className="k">Your server</div><div className="v">Unbound Connector</div></div>
        <div className="link" aria-hidden="true"><span className="line"></span>same server</div>
        <div className="node"><div className="k">Your server</div><div className="v">Hermes</div></div>
      </div>
    </div>
  </div>

  <hr className="section-divider" />

  <section aria-labelledby="before">
    <div className="wrap narrow">
      <p className="eyebrow" style={{ color: "var(--cyan)" }}>Before you start</p>
      <h2 id="before" className="h2 font-display">Hermes already answers on your server.</h2>
      <p className="sub">No server yet? The app can create one for you: choose <strong>Set up a server for me</strong> instead.</p>
      <ul className="checklist">
        <li><span className="tick" aria-hidden="true">✓</span><div><strong>A Linux server you can open a terminal on</strong><p>x64 or arm64, with systemd, curl and OpenSSL 3. Ubuntu 22.04 or newer and Debian 12 have all of these.</p></div></li>
        <li><span className="tick" aria-hidden="true">✓</span><div><strong>Hermes, with a model, answering in its own terminal</strong><p>Follow the Hermes Agent install guide and give it a model. OpenClaw works too.</p></div></li>
        <li><span className="tick" aria-hidden="true">✓</span><div><strong>Hermes running as a service <span className="tag">often missed</span></strong><p>So Hermes starts again after a reboot. Run this once, as the user who runs Hermes. The connector sets up its own service; this one is for Hermes.</p>
          <div className="code"><pre><code>hermes gateway install</code></pre><CopyCommand command={"hermes gateway install"} label={"Copy: hermes gateway install"} /></div></div></li>
        <li><span className="tick" aria-hidden="true">✓</span><div><strong>The UnboundChat app</strong><p>On Android, Windows or Linux. <Link href="/#download" style={{ color: "var(--cyan)" }}>Get the app</Link></p></div></li>
      </ul>
    </div>
  </section>

  <hr className="section-divider" />

  <section aria-labelledby="steps">
    <div className="wrap narrow">
      <p className="eyebrow" style={{ color: "var(--cyan)" }}>Connect</p>
      <h2 id="steps" className="h2 font-display">Three steps. One command.</h2>
      <ol className="steps">
        <li className="step">
          <span className="num" aria-hidden="true">1</span>
          <div>
            <h3>Open the app and ask for a command</h3>
            <p>The app makes a command just for your phone. It works for 10 minutes.</p>
            <div className="path" aria-label="First start: Connect my agent. Or later: Settings, Agents, Pair your agent.">
              <span className="small">First start:</span><span className="chip primary">Connect my agent</span>
            </div>
            <div className="path">
              <span className="small">Already using the app:</span><span className="chip">Settings</span><span className="arrow" aria-hidden="true">→</span><span className="chip">Agents</span><span className="arrow" aria-hidden="true">→</span><span className="chip primary">Pair your agent</span>
            </div>
          </div>
        </li>
        <li className="step">
          <span className="num" aria-hidden="true">2</span>
          <div>
            <h3>Run it on your server</h3>
            <p>Tap <strong>Copy</strong> in the app and paste the command into your server&apos;s terminal, as the user who runs Hermes. It downloads Unbound Connector, checks its signature, installs it and pairs it with your phone.</p>
            <div className="code" aria-label="Example of the app&apos;s command. Your own command has your one-time code."><pre><code><span className="comment"># Example. Copy your own command from the app.</span>{'\n'}curl -fsSL https://unboundchat.net/connector/install.sh | sh -s -- \{'\n'}  --version {CONNECTOR_VERSION} --user --pair <span className="ph">&apos;YOUR-ONE-TIME-CODE&apos;</span></code></pre></div>
            <p className="small">Got <em>This command expired</em> in the app? Tap <strong>Get a new command</strong> and run that one.</p>
          </div>
        </li>
        <li className="step">
          <span className="num" aria-hidden="true">3</span>
          <div>
            <h3>Start chatting</h3>
            <p>The app shows <strong>Agent paired</strong>. Tap <strong>Start chatting</strong>. Only your phone and your server can read these chats.</p>
          </div>
        </li>
      </ol>
      <div className="note info" role="note">
        <span className="i" aria-hidden="true">i</span>
        <div><strong>Where do Hermes scheduled jobs and reports go?</strong>
        <p>For Encrypted-mode Hermes connections, the connector configures an UnboundChat home target automatically, unless you already chose a Relay home target. A running Hermes gateway picks up the new target after it restarts. The app hides Hermes&apos;s stock &quot;No home channel&quot; notice.</p></div>
      </div>
    </div>
  </section>

  <div className="paper">
    <section aria-labelledby="maintain">
      <div className="wrap">
        <p className="eyebrow">Keep it running</p>
        <h2 id="maintain" className="h2 font-display">Updates happen on their own.</h2>
        <div className="grid2">
          <div className="card">
            <h3>Updates</h3>
            <ul>
              <li>Once a day and after each boot, the connector installs the newest signed release.</li>
              <li>It never installs an unsigned file and never goes back to an older version.</li>
              <li>If the new version fails its health check, the old one comes back.</li>
              <li>Your pairing, chats and settings stay as they are.</li>
            </ul>
            <p style={{ marginTop: "18px" }}><strong>Installed before {CONNECTOR_VERSION}?</strong> Run this once to turn on automatic updates:</p>
            <div className="code"><pre><code>unbound-connector update</code></pre><CopyCommand command={"unbound-connector update"} label={"Copy: unbound-connector update"} /></div>
            <p className="small" style={{ color: "rgba(17,21,29,.6)", marginTop: "10px" }}>System install: <code className="inline">sudo unbound-connector update --system</code>. To turn automatic updates off after installing, run <code className="inline">unbound-connector install --user --no-auto-update</code>, or for a system install <code className="inline">sudo unbound-connector install --system --no-auto-update</code>. On a server the app set up, add <code className="inline">--config /home/unbound/.config/unbound-connector/config.json</code>. The command also checks once, and can install an update and restart the service.</p>
          </div>
          <div className="card">
            <h3>Uninstall</h3>
            <p style={{ marginTop: "10px" }}>Stop the service, then remove it and the program:</p>
            <div className="code"><pre><code>systemctl --user disable --now unbound-connector-update.timer unbound-connector-update.service{'\n'}systemctl --user disable --now unbound-connector.service{'\n'}rm ~/.config/systemd/user/unbound-connector.service ~/.config/systemd/user/unbound-connector-update.timer ~/.config/systemd/user/unbound-connector-update.service{'\n'}systemctl --user daemon-reload{'\n'}rm ~/.local/bin/unbound-connector \{'\n'}   ~/.local/bin/unbound-connector.release-public.pem</code></pre><CopyCommand command={"systemctl --user disable --now unbound-connector-update.timer unbound-connector-update.service\nsystemctl --user disable --now unbound-connector.service\nrm ~/.config/systemd/user/unbound-connector.service ~/.config/systemd/user/unbound-connector-update.timer ~/.config/systemd/user/unbound-connector-update.service\nsystemctl --user daemon-reload\nrm ~/.local/bin/unbound-connector ~/.local/bin/unbound-connector.release-public.pem"} label={"Copy the uninstall commands"} /></div>
            <ul>
              <li>This keeps the connector&apos;s settings and pairing, so a reinstall picks up where it left off.</li>
              <li>To also forget the pairing, delete <code className="inline">~/.config/unbound-connector</code> and <code className="inline">~/.local/share/unbound-connector</code>. This cannot be undone.</li>
              <li>Remove the agent in the app too: <strong>Settings → Agents</strong>.</li>
            </ul>
          </div>
        </div>
      </div>
    </section>
  </div>

  <section aria-labelledby="help">
    <div className="wrap">
      <p className="eyebrow" style={{ color: "var(--cyan)" }}>Something wrong?</p>
      <h2 id="help" className="h2 font-display">Ask the connector.</h2>
      <div className="help">
        <div className="node"><div className="v font-code">unbound-connector status</div><p>Is it running and paired?</p></div>
        <div className="node"><div className="v font-code">unbound-connector doctor</div><p>Checks the setup, Hermes included, and says what to fix.</p></div>
        <div className="node"><div className="v font-code">unbound-connector logs</div><p>Recent events. They never contain your messages.</p></div>
      </div>
      <p className="sub">Still stuck? In the app, open <strong>Settings → Contact developer</strong> and send your logs. <Link href="/support/" style={{ color: "var(--cyan)" }}>Support &amp; FAQ</Link></p>
      <div className="dev" aria-label="For developers">
        <Link href="/connector/docs/install.md">Build from source and all install options</Link>
        <Link href="/connector/docs/e2e.md">Encryption protocol</Link>
        <Link href="/connector/docs/SIGNING.md">Release signing</Link>
      </div>
    </div>
  </section>
</main>

<footer>
  <div className="wrap">
    <div><Link href="/">Home</Link><Link href="/security/">Security</Link><Link href="/privacy/">Privacy Policy</Link><Link href="/support/">Support</Link></div>
    <span>Hermes Agent is made by Nous Research. Unbound Connector is made by UnboundChat.</span>
  </div>
</footer>
</div>;
}
