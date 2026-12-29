// SPDX-License-Identifier: MIT
import { describe, expect, it } from "vitest";
import { safeMediaDispositionFilename } from "../src/private-media";

describe("private media download filename", () => {
  it.each([
    ["report.txt", "txt"],
    ["report.csv", "csv"],
    ["report.docx", "docx"],
    ["report.pdf", "pdf"],
    ["test-čšćžđ-claude.txt", "txt"],
    ["a.tar.gz", "gz"],
    ["report.TXT", "txt"],
    ["REPORT.PDF", "pdf"],
    ["archive.tar.gz", "gz"],
    ["a.1234567890", "1234567890"],
  ])("keeps only the safe final suffix of %s", (filename, extension) => {
    expect(safeMediaDispositionFilename("application/octet-stream", filename))
      .toBe(`attachment.${extension}`);
  });

  it.each([
    "report", "a.ph p", 'a.tx"t', "a.", "../x",
    `a.${"x".repeat(40)}`, "a.txt/evil", "a.txt\\evil", "a.téxt",
    "a.txt\r\nInjected: yes", "a.txt\n", "a.txt\r\n", "a.tx\u0000t", "a.K",
    'a.ph"p', "x.", ".hidden", "a.verylongextension123", "a.t\r\nxt", "a.ex;e",
  ])("falls back to MIME for an absent or unsafe suffix: %s", (filename) => {
    expect(safeMediaDispositionFilename("text/plain", filename))
      .toBe("attachment.txt");
    expect(safeMediaDispositionFilename("application/x-unknown", filename))
      .toBe("attachment.bin");
  });

  it.each([
    ["text/plain", "txt"], ["text/csv", "csv"], ["text/markdown", "md"],
    ["application/json", "json"], ["application/xml", "xml"],
    ["text/xml", "xml"], ["text/html", "html"], ["application/pdf", "pdf"],
    ["application/msword", "doc"],
    ["application/vnd.openxmlformats-officedocument.wordprocessingml.document", "docx"],
    ["application/vnd.ms-excel", "xls"],
    ["application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", "xlsx"],
    ["application/vnd.ms-powerpoint", "ppt"],
    ["application/vnd.openxmlformats-officedocument.presentationml.presentation", "pptx"],
    ["application/vnd.oasis.opendocument.text", "odt"],
    ["application/vnd.oasis.opendocument.spreadsheet", "ods"],
    ["application/rtf", "rtf"], ["text/rtf", "rtf"], ["application/zip", "zip"],
    ["image/png", "png"], ["image/jpeg", "jpg"], ["image/gif", "gif"],
    ["image/webp", "webp"], ["image/heic", "heic"], ["video/mp4", "mp4"],
    ["video/quicktime", "mov"], ["video/webm", "webm"], ["audio/mpeg", "mp3"],
    ["audio/mp4", "m4a"], ["audio/aac", "aac"], ["audio/ogg", "ogg"],
    ["audio/opus", "opus"], ["audio/wav", "wav"], ["audio/flac", "flac"],
  ])("uses %s when no filename is available", (mime, extension) => {
    expect(safeMediaDispositionFilename(mime)).toBe(`attachment.${extension}`);
    expect(safeMediaDispositionFilename(mime, "report"))
      .toBe(`attachment.${extension}`);
  });

  it("uses bin for unknown MIME without a safe suffix", () => {
    expect(safeMediaDispositionFilename("application/x-unknown"))
      .toBe("attachment.bin");
    expect(safeMediaDispositionFilename("toString")).toBe("attachment.bin");
    expect(safeMediaDispositionFilename("__proto__")).toBe("attachment.bin");
  });
});
