import { randomInt } from 'node:crypto';
import { crc32 } from 'node:zlib';

// A Zig package fingerprint: packed u64 with
// lower 32 bits = random id in [1, 0xFFFFFFFE], upper 32 bits = CRC-32 of name
export function generateZigFingerprint(name) {
  const id = BigInt(randomInt(1, 0xfffffffe));
  const checksum = BigInt(crc32(Buffer.from(name)) >>> 0);
  const fingerprint = (checksum << 32n) | id;
  return '0x' + fingerprint.toString(16).padStart(16, '0');
}
