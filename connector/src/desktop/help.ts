// SPDX-License-Identifier: MIT
import type { PhoneAppTransport, PhoneRequestEvent } from '../mcp/transport';
import { desktopHelpHint } from './viewer';
/** The existing phone broker saves the request before this publication hook.
 * This port is confidential: its implementation must seal the event before the
 * tunnel sees it. Only the separate constant hint is allowed in wake metadata.
 */
export interface EncryptedDesktopHelpPort {
  publish(event: PhoneRequestEvent, hint: { notify_class: 'attention' }): void;
}
export class DesktopHelpTransport implements PhoneAppTransport {
  constructor(private readonly help: EncryptedDesktopHelpPort, private readonly other: PhoneAppTransport) {}
  attachPhone(...args: Parameters<PhoneAppTransport['attachPhone']>): void { this.other.attachPhone(...args); }
  detachPhone(bindingId: string): void { this.other.detachPhone?.(bindingId); }
  readPhoneMedia(bindingId: string, phoneId: string, mediaId: string, maxBytes: number): Promise<Uint8Array> {
    if (!this.other.readPhoneMedia) return Promise.reject(Error('unsupported_capability'));
    return this.other.readPhoneMedia(bindingId, phoneId, mediaId, maxBytes);
  }
  publishPhone(event: PhoneRequestEvent): void {
    if (event.tool === 'desktop_request_help') this.help.publish(event, desktopHelpHint());
    else this.other.publishPhone(event);
  }
}
