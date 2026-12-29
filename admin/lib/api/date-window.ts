// SPDX-License-Identifier: MIT
// A days=N window covers exactly N UTC calendar dates, including today.
export function utcDateWindow(days: number, now: Date = new Date()): {
  startDate: string;
  endDateExclusive: string;
} {
  const { startIso, endIsoExclusive } = utcTimestampWindow(days, now);
  return {
    startDate: startIso.slice(0, 10),
    endDateExclusive: endIsoExclusive.slice(0, 10),
  };
}

export function utcTimestampWindow(days: number, now: Date = new Date()): {
  startIso: string;
  endIsoExclusive: string;
} {
  const year = now.getUTCFullYear();
  const month = now.getUTCMonth();
  const day = now.getUTCDate();
  return {
    startIso: new Date(Date.UTC(year, month, day - (days - 1))).toISOString(),
    endIsoExclusive: new Date(Date.UTC(year, month, day + 1)).toISOString(),
  };
}
