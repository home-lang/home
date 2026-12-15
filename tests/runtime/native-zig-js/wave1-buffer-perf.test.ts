import { describe, expect, test } from 'bun:test';

describe('Wave 1: Native Zig Buffer codecs & unified startup', () => {
  test('all 7 encodings roundtrip accurately including subarrays and edge cases', () => {
    const raw = Buffer.from([0x00, 0x01, 0x0f, 0x7f, 0x80, 0xfe, 0xff, 0x41, 0x42, 0x43]);
    expect(Buffer.from(raw.toString('hex'), 'hex')).toEqual(raw);
    expect(Buffer.from(raw.toString('base64'), 'base64')).toEqual(raw);
    expect(Buffer.from(raw.toString('base64url'), 'base64url')).toEqual(raw);
    expect(Buffer.from(raw.toString('latin1'), 'latin1')).toEqual(raw);
    expect(raw.toString('ascii')).toBe('\x00\x01\x0f\x7f\x00~\x7fABC');

    // Subarray with non-zero byteOffset
    const sub = raw.subarray(2, 7);
    expect(sub.toString('hex')).toBe('0f7f80feff');
    expect(sub.toString('base64')).toBe('D3+A/v8=');
    expect(sub.toString('base64url')).toBe('D3-A_v8');
    expect(sub.toString('hex', 1, 4)).toBe('7f80fe');

    // UTF-16LE including odd byte length truncation
    const u16 = Buffer.from('Hello 🌍!', 'utf16le');
    expect(u16.toString('utf16le')).toBe('Hello 🌍!');
    const oddU16 = Buffer.from([0x41, 0x00, 0x42, 0x00, 0x43]);
    expect(oddU16.toString('utf16le')).toBe('AB');

    // Hex truncation on non-hex & low-byte masking
    expect(Buffer.from('4142zz43', 'hex').toString('utf8')).toBe('AB');
    expect(Buffer.from('414', 'hex').toString('hex')).toBe('41');
    expect(Buffer.from('\u0134\u0131', 'hex').toString('utf8')).toBe('A');

    // Base64 ignores whitespace, accepts base64url alphabet, stops at '='
    expect(Buffer.from('SGVs\n bG8=ignored', 'base64').toString('utf8')).toBe('Hello');
    expect(Buffer.from('D3-A_v8', 'base64').toString('hex')).toBe('0f7f80feff');
  });

  test('UTF-8 encoding/decoding preserves surrogates as U+FFFD and WHATWG maximal subparts', () => {
    // Surrogate pairs & lone surrogates
    const valid = 'ASCII café 日本語 🚀𐐷';
    const encoded = Buffer.from(valid, 'utf8');
    expect(encoded.toString('utf8')).toBe(valid);
    expect(Buffer.byteLength(valid, 'utf8')).toBe(encoded.length);

    const loneHigh = Buffer.from('a\ud800b', 'utf8');
    expect(loneHigh.toString('hex')).toBe('61efbfbd62');
    expect(Buffer.byteLength('a\ud800b', 'utf8')).toBe(5);
    const loneLow = Buffer.from('a\udc00b', 'utf8');
    expect(loneLow.toString('hex')).toBe('61efbfbd62');

    // WHATWG maximal subpart: truncated 3-byte (e2 82) + 'A' => single U+FFFD + 'A'
    expect(Buffer.from([0xe2, 0x82, 0x41]).toString('utf8')).toBe('\ufffdA');
    // Truncated 4-byte (f0 9f 98) + 'Z' => single U+FFFD + 'Z'
    expect(Buffer.from([0xf0, 0x9f, 0x98, 0x5a]).toString('utf8')).toBe('\ufffdZ');
    // Overlong 2-byte C0 80 => two U+FFFD
    expect(Buffer.from([0xc0, 0x80]).toString('utf8')).toBe('\ufffd\ufffd');
    // Surrogate encoded in UTF-8 ED A0 80 => three U+FFFD
    expect(Buffer.from([0xed, 0xa0, 0x80]).toString('utf8')).toBe('\ufffd\ufffd\ufffd');
  });

  test('native Buffer.indexOf, lastIndexOf, includes, and compare work on full and sliced buffers', () => {
    const big = Buffer.from('xx' + 'a'.repeat(4096) + 'needle' + 'b'.repeat(4096) + 'needle' + 'yy');
    const view = big.subarray(2, big.length - 2);
    expect(view.indexOf('needle')).toBe(4096);
    expect(view.indexOf('needle', 4097)).toBe(4096 + 6 + 4096);
    expect(view.lastIndexOf('needle')).toBe(4096 + 6 + 4096);
    expect(view.lastIndexOf('needle', 5000)).toBe(4096);
    expect(view.includes('needle')).toBe(true);
    expect(view.includes('missing')).toBe(false);
    expect(view.indexOf(0x62)).toBe(4096 + 6);
    expect(view.lastIndexOf(0x61)).toBe(4095);

    const a = Buffer.from('xxabcdefyy').subarray(2, 8);
    const b = Buffer.from('zzabcdfgww').subarray(2, 8);
    expect(Buffer.compare(a, b)).toBe(-1);
    expect(Buffer.compare(b, a)).toBe(1);
    expect(a.compare(b, 0, 4, 0, 4)).toBe(0);
    expect(a.compare(b, 0, 5, 0, 5)).toBe(-1);
    expect(Buffer.compare(a, Buffer.from('abcdef'))).toBe(0);
  });
});
