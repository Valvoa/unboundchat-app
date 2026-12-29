// SPDX-License-Identifier: MIT
import { exact } from './wire';

export const DEVICE_PROFILES_CAPABILITY = 'device_profiles_v1';
export interface DeviceProfile {
  name?: string;
  platform?: 'android' | 'ios' | 'macos' | 'windows' | 'linux';
  added_at?: number;
  /** Private provenance: v1 readers reject this field on the wire. */
  added_by?: string;
  last_seen_at?: number;
}

export function deviceProfile(body: any): Pick<DeviceProfile, 'name' | 'platform'> {
  exact(body, ['name', 'platform']);
  if (typeof body.name !== 'string' || !['android', 'ios', 'macos', 'windows', 'linux'].includes(body.platform))
    throw Error('invalid_shape');
  const name = body.name.replace(/[\u0000-\u001f\u007f-\u009f]/g, '').trim();
  if ([...name].length < 1 || [...name].length > 64) throw Error('invalid_shape');
  return { name, platform: body.platform };
}
