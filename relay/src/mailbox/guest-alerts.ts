// SPDX-License-Identifier: MIT
import { GUEST_GLOBAL_DAILY } from "../limits";
import type { GuestAdmissionAlert } from "./boot-creation-budget";

export interface OpsAlertEnvironment {
  OPS_ALERT_EMAIL?: SendEmail;
  OPS_ALERT_TO?: string;
}

type Outcome = "sent" | "failed" | "unconfigured";
type AlertErrorType = "none" | "ConfigurationError" | "TimeoutError" | "TypeError" | "Error";
const resultCodes = {
  sent: "ops_alert_email_sent", failed: "ops_alert_email_failed", unconfigured: "ops_alert_email_unconfigured",
} as const;
function log(outcome: Outcome, errorType: AlertErrorType): void {
  // Neither provider exceptions nor configuration values may reach telemetry.
  console.log(JSON.stringify({ code: resultCodes[outcome], errorType }));
}

class AlertTimeout extends Error {}
function errorType(error: unknown): AlertErrorType {
  return error instanceof AlertTimeout ? "TimeoutError" : error instanceof TypeError ? "TypeError" : "Error";
}
async function deadline<T>(work: () => Promise<T>): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([
      work(),
      new Promise<never>((_resolve, reject) => {
        timer = setTimeout(() => {
          reject(new AlertTimeout());
        }, 5000);
      }),
    ]);
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}

function emailMessage(to: string, alert: GuestAdmissionAlert, test: boolean): EmailMessageBuilder {
  const { threshold, count, date } = alert, ceiling = GUEST_GLOBAL_DAILY;
  const subject = threshold === 100
    ? `UnboundChat: Guest setups reached today's limit (${count}/${ceiling}) — new Guest setups now wait until 00:00 UTC`
    : `UnboundChat: Guest setups at ${threshold}% of today's limit (${count}/${ceiling})`;
  const lines = [
    ...(test ? ["TEST alert only. No Guest quota was charged or changed."] : []),
    `Level: ${threshold}%. Guest setups: ${count}. Daily ceiling: ${ceiling}. UTC date: ${date}.`,
    threshold === 100
      ? "New Guest setups now wait until 00:00 UTC, when the daily ceiling resets."
      : "New Guest setups continue until the daily ceiling is reached; further setups then wait until 00:00 UTC.",
    "Paired agents are unaffected.",
  ];
  return {
    from: { email: "alerts@unboundchat.net", name: "UnboundChat alerts" },
    to, subject: `${test ? "[TEST] " : ""}${subject}`,
    text: lines.join("\n\n"), html: lines.map(line => `<p>${line}</p>`).join("\n"),
  };
}

async function email(env: OpsAlertEnvironment, alert: GuestAdmissionAlert, test: boolean): Promise<void> {
  if (!env.OPS_ALERT_EMAIL || !env.OPS_ALERT_TO?.trim()) {
    log("unconfigured", "ConfigurationError");
    return;
  }
  try {
    // SendEmail's installed builder overload composes both MIME alternatives.
    // Its API has no cancellation signal; a timeout is unknown and not retried.
    const binding = env.OPS_ALERT_EMAIL, message = emailMessage(env.OPS_ALERT_TO, alert, test);
    await deadline(() => binding.send(message));
    log("sent", "none");
  } catch (error) {
    log("failed", errorType(error));
  }
}

/** Only committed markers reach here. Email delivery settles its own
 * failure; the caller retains the task with the global object's waitUntil. */
export async function deliverGuestAlerts(env: OpsAlertEnvironment, alerts: readonly GuestAdmissionAlert[], test = false): Promise<void> {
  await Promise.all(alerts.map(alert => email(env, alert, test)));
}
