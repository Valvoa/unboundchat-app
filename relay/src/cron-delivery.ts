// SPDX-License-Identifier: MIT
interface CronDelivery {
  jobName: string;
  jobId: string | null;
  body: string;
  /** UTF-16 offset into the original message. */
  bodyStart: number;
}

const headerPattern = /^Cronjob Response: ([^\r\n]*)\r?\n\(job_id: ([^)\r\n]*)\)[ \t]*\r?\n-------------[ \t]*\r?\n[ \t]*\r?\n/;
const footerPrefix = 'To stop or manage this job, send me a new message (e.g. "stop reminder ';
const footerSuffix = '").';

// Dart's Unicode whitespace includes NEL, which JavaScript trim omits.
// Scan once so both parsers accept exactly the same trailing whitespace.
function trimRight(value: string): string {
  let end = value.length;
  while (end > 0) {
    const character = value[end - 1]!;
    if (character !== "\u0085" && character.trim() !== "") break;
    end--;
  }
  return value.substring(0, end);
}

/** Only message edges are recognized. Every scan is linear. */
export function parseCronDelivery(content: string): CronDelivery | null {
  const header = headerPattern.exec(content);
  const headerName = header == null ? undefined : trimRight(header[1]!);
  const hasHeader = headerName != null && headerName.length > 0;
  const start = hasHeader ? header![0].length : 0;
  let end = content.length;
  let footerName: string | null = null;
  const trimmed = trimRight(content);
  const lineStart = trimmed.lastIndexOf("\n") + 1;
  const line = trimmed.substring(lineStart);
  if (line.startsWith(footerPrefix) && line.endsWith(footerSuffix)) {
    const name = line.substring(footerPrefix.length, line.length - footerSuffix.length);
    const separator = content.substring(0, lineStart);
    const separatorLength = separator.endsWith("\r\n\r\n") ? 4 : separator.endsWith("\n\n") ? 2 : 0;
    if (separatorLength !== 0 && trimRight(name).length > 0 && !name.includes("\r") && (!hasHeader || name === headerName)) {
      footerName = name;
      end = Math.max(start, lineStart - separatorLength);
    }
  }
  if (!hasHeader && footerName === null) return null;
  return { jobName: hasHeader ? headerName! : footerName!, jobId: hasHeader ? header![2]! : null,
    body: content.substring(start, end), bodyStart: start };
}
