// Real Bun.* API extensions for Home's native zig-js runtime.
globalThis.__home_tool_bun_extras_factory = function(deps) {
  'use strict';
  const {
    bunApi, Buffer, inspectMod, cryptoApi, zlibApi, urlApi, posixPath, childProcess,
    timers, isDeepStrictEqual, isDeepEqual, inspectValue, fs, sqliteApi,
    nativePasswordHash, nativePasswordVerify, nativeBunHash, blobBytes,
  } = deps;

  bunApi.version = '1.4.4';
  bunApi.revision = 'home-zig-js';
  if (process.argv && process.argv.length > 1) bunApi.main = process.argv[1];

  function bunLooseDeepEquals(a, b, seen) {
    if (Object.is(a, b)) return true;
    if (a === null || b === null || typeof a !== 'object' || typeof b !== 'object') return false;
    if (Array.isArray(a) !== Array.isArray(b)) return false;
    if (a instanceof Date && b instanceof Date) return Object.is(a.getTime(), b.getTime());
    if (a instanceof RegExp && b instanceof RegExp) return a.source === b.source && a.flags === b.flags;
    if (ArrayBuffer.isView(a) && ArrayBuffer.isView(b)) return isDeepStrictEqual(a, b);
    if (!seen) seen = new Map();
    if (seen.get(a) === b) return true;
    seen.set(a, b);
    if (Array.isArray(a)) {
      if (a.length !== b.length) return false;
      for (let i = 0; i < a.length; i++) if (!bunLooseDeepEquals(a[i], b[i], seen)) return false;
      return true;
    }
    if (a instanceof Set && b instanceof Set) {
      if (a.size !== b.size) return false;
      for (const v of a) if (!b.has(v)) return false;
      return true;
    }
    if (a instanceof Map && b instanceof Map) {
      if (a.size !== b.size) return false;
      for (const [k, v] of a) if (!b.has(k) || !bunLooseDeepEquals(v, b.get(k), seen)) return false;
      return true;
    }
    const keysA = Object.keys(a).filter(k => a[k] !== undefined);
    const keysB = Object.keys(b).filter(k => b[k] !== undefined);
    if (keysA.length !== keysB.length) return false;
    for (const k of keysA) {
      if (!Object.prototype.hasOwnProperty.call(b, k) || !bunLooseDeepEquals(a[k], b[k], seen)) return false;
    }
    return true;
  }

  bunApi.deepEquals = function deepEquals(a, b, strict = false) {
    return strict ? isDeepStrictEqual(a, b) : bunLooseDeepEquals(a, b);
  };

  bunApi.escapeHTML = function escapeHTML(value) {
    // A page escapes every value it shows, and most hold none of these. Both
    // calls read the text natively, so nothing is looked at one by one here.
    let s = '' + value;
    if (s.includes('&')) s = s.replaceAll('&', '&amp;');
    if (s.includes('<')) s = s.replaceAll('<', '&lt;');
    if (s.includes('>')) s = s.replaceAll('>', '&gt;');
    if (s.includes('"')) s = s.replaceAll('"', '&quot;');
    if (s.includes("'")) s = s.replaceAll("'", '&#x27;');
    return s;
  };

  // Shared ANSI escape scanner + Unicode grapheme/width engine
  function scanAnsiSequence(str, index) {
    const len = str.length;
    if (index >= len) return null;
    const c0 = str.charCodeAt(index);

    // C1 8-bit control introducers
    if (c0 === 0x9b) {
      // C1 CSI
      return scanCsi(str, index, index + 1, '\x9b');
    }
    if (c0 === 0x9d) {
      // C1 OSC
      return scanOsc(str, index, index + 1, '\x9d');
    }
    if (c0 === 0x90 || c0 === 0x98 || c0 === 0x9e || c0 === 0x9f) {
      // C1 DCS / SOS / PM / APC
      return scanControlString(str, index, index + 1);
    }
    if (c0 === 0x9c) {
      // Standalone C1 ST
      return { kind: 'control', end: index + 1, seq: str.slice(index, index + 1) };
    }
    if (c0 !== 0x1b) return null;
    if (index + 1 >= len) return { kind: 'control', end: len, seq: str.slice(index, len) };

    const c1 = str.charCodeAt(index + 1);
    if (c1 === 0x5b) {
      // ESC [ (CSI)
      return scanCsi(str, index, index + 2, '\x1b[');
    }
    if (c1 === 0x5d) {
      // ESC ] (OSC)
      return scanOsc(str, index, index + 2, '\x1b]');
    }
    if (c1 === 0x50 || c1 === 0x58 || c1 === 0x5e || c1 === 0x5f) {
      // ESC P (DCS), ESC X (SOS), ESC ^ (PM), ESC _ (APC)
      return scanControlString(str, index, index + 2);
    }
    if (c1 === 0x5c) {
      // Standalone ESC \ (ST)
      return { kind: 'control', end: index + 2, seq: str.slice(index, index + 2) };
    }
    if (c1 >= 0x20 && c1 <= 0x7e) {
      return { kind: 'control', end: index + 2, seq: str.slice(index, index + 2) };
    }
    return { kind: 'control', end: index + 1, seq: str.slice(index, index + 1) };
  }

  function scanCsi(str, start, j, prefix) {
    const len = str.length;
    const paramStart = j;
    let hasNonSgrParam = false;
    while (j < len) {
      const ch = str.charCodeAt(j);
      if (ch >= 0x30 && ch <= 0x3f) {
        if (ch >= 0x3c) hasNonSgrParam = true; // < = > ?
        j++;
      } else {
        break;
      }
    }
    const paramEnd = j;
    let hasIntermediate = false;
    while (j < len) {
      const ch = str.charCodeAt(j);
      if (ch >= 0x20 && ch <= 0x2f) {
        hasIntermediate = true;
        j++;
      } else {
        break;
      }
    }
    if (j < len) {
      const finalByte = str.charCodeAt(j);
      if (finalByte >= 0x40 && finalByte <= 0x7e) {
        const end = j + 1;
        const seq = str.slice(start, end);
        if (finalByte === 0x6d && !hasNonSgrParam && !hasIntermediate) {
          return { kind: 'sgr', end, seq, prefix, params: str.slice(paramStart, paramEnd) };
        }
        return { kind: 'control', end, seq };
      }
      // Malformed non-CSI byte: stop right before it so visible text is not swallowed
      return { kind: 'control', end: j, seq: str.slice(start, j) };
    }
    // Truncated CSI tail at end of string
    return { kind: 'control', end: len, seq: str.slice(start, len) };
  }

  function scanOsc(str, start, payloadStart, prefix) {
    const len = str.length;
    let j = payloadStart;
    let terminator = null;
    let payloadEnd = len;
    while (j < len) {
      const ch = str.charCodeAt(j);
      if (ch === 0x07) {
        payloadEnd = j;
        terminator = '\x07';
        j += 1;
        break;
      }
      if (ch === 0x1b && j + 1 < len && str.charCodeAt(j + 1) === 0x5c) {
        payloadEnd = j;
        terminator = '\x1b\\';
        j += 2;
        break;
      }
      if (ch === 0x9c) {
        payloadEnd = j;
        terminator = '\x9c';
        j += 1;
        break;
      }
      j++;
    }
    const seq = str.slice(start, j);
    if (terminator !== null) {
      const payload = str.slice(payloadStart, payloadEnd);
      if (payload.startsWith('8;')) {
        const secondSemi = payload.indexOf(';', 2);
        if (secondSemi !== -1) {
          const url = payload.slice(secondSemi + 1);
          if (url.length > 0) {
            return { kind: 'osc8_open', end: j, seq, prefix, terminator, url };
          }
          return { kind: 'osc8_close', end: j, seq, prefix, terminator };
        }
      }
    }
    return { kind: 'control', end: j, seq };
  }

  function scanControlString(str, start, j) {
    const len = str.length;
    while (j < len) {
      const ch = str.charCodeAt(j);
      if (ch === 0x07 || ch === 0x9c) {
        j += 1;
        break;
      }
      if (ch === 0x1b && j + 1 < len && str.charCodeAt(j + 1) === 0x5c) {
        j += 2;
        break;
      }
      j++;
    }
    return { kind: 'control', end: j, seq: str.slice(start, j) };
  }

  function isZeroWidthCodePoint(cp) {
    return cp <= 0x1f || (cp >= 0x7f && cp <= 0x9f) || cp === 0xad ||
      (cp >= 0x300 && cp <= 0x36f) ||
      (cp >= 0x483 && cp <= 0x489) ||
      (cp >= 0x591 && cp <= 0x5bd) || cp === 0x5bf ||
      cp === 0x5c1 || cp === 0x5c2 || cp === 0x5c4 || cp === 0x5c5 || cp === 0x5c7 ||
      (cp >= 0x610 && cp <= 0x61a) || (cp >= 0x64b && cp <= 0x65f) || cp === 0x670 ||
      (cp >= 0x6d6 && cp <= 0x6dc) || (cp >= 0x6df && cp <= 0x6e4) ||
      cp === 0x6e7 || cp === 0x6e8 || (cp >= 0x6ea && cp <= 0x6ed) ||
      (cp >= 0x1ab0 && cp <= 0x1aff) ||
      (cp >= 0x1dc0 && cp <= 0x1dff) ||
      (cp >= 0x200b && cp <= 0x200f) ||
      (cp >= 0x202a && cp <= 0x202e) ||
      (cp >= 0x2060 && cp <= 0x206f) ||
      (cp >= 0x20d0 && cp <= 0x20ff) ||
      (cp >= 0xfe00 && cp <= 0xfe0f) ||
      (cp >= 0xfe20 && cp <= 0xfe2f) ||
      cp === 0xfeff ||
      (cp >= 0x1f3fb && cp <= 0x1f3ff) ||
      (cp >= 0xe0020 && cp <= 0xe007f) ||
      (cp >= 0xe0100 && cp <= 0xe01ef);
  }

  function isWideCodePoint(cp) {
    if (cp < 0x1100) return false;
    return (
      cp <= 0x115f ||
      cp === 0x231a || cp === 0x231b || cp === 0x2329 || cp === 0x232a ||
      (cp >= 0x23e9 && cp <= 0x23ec) || cp === 0x23f0 || cp === 0x23f3 ||
      cp === 0x25fd || cp === 0x25fe ||
      cp === 0x2614 || cp === 0x2615 || (cp >= 0x2648 && cp <= 0x2653) ||
      cp === 0x267f || cp === 0x2693 || cp === 0x26a1 || cp === 0x26aa || cp === 0x26ab ||
      cp === 0x26bd || cp === 0x26be || cp === 0x26c4 || cp === 0x26c5 ||
      cp === 0x26ce || cp === 0x26d4 || cp === 0x26ea || cp === 0x26f2 || cp === 0x26f3 ||
      cp === 0x26f5 || cp === 0x26fa || cp === 0x26fd ||
      cp === 0x2705 || cp === 0x270a || cp === 0x270b || cp === 0x2728 ||
      cp === 0x274c || cp === 0x274e || (cp >= 0x2753 && cp <= 0x2755) || cp === 0x2757 ||
      (cp >= 0x2795 && cp <= 0x2797) || cp === 0x27b0 || cp === 0x27bf ||
      cp === 0x2b1b || cp === 0x2b1c || cp === 0x2b50 || cp === 0x2b55 ||
      (cp >= 0x2e80 && cp <= 0x3247 && cp !== 0x303f) ||
      (cp >= 0x3250 && cp <= 0x4dbf) ||
      (cp >= 0x4e00 && cp <= 0xa4c6) ||
      (cp >= 0xa960 && cp <= 0xa97c) ||
      (cp >= 0xac00 && cp <= 0xd7a3) ||
      (cp >= 0xf900 && cp <= 0xfaff) ||
      (cp >= 0xfe10 && cp <= 0xfe19) ||
      (cp >= 0xfe30 && cp <= 0xfe6b) ||
      (cp >= 0xff01 && cp <= 0xff60) ||
      (cp >= 0xffe0 && cp <= 0xffe6) ||
      (cp >= 0x16fe0 && cp <= 0x16fe4) || cp === 0x16ff0 || cp === 0x16ff1 ||
      (cp >= 0x17000 && cp <= 0x187f7) || (cp >= 0x18800 && cp <= 0x18cd5) ||
      (cp >= 0x18d00 && cp <= 0x18d08) || (cp >= 0x1aff0 && cp <= 0x1b167) ||
      (cp >= 0x1b170 && cp <= 0x1b2fb) ||
      cp === 0x1f004 || cp === 0x1f0cf || cp === 0x1f18e || (cp >= 0x1f191 && cp <= 0x1f19a) ||
      (cp >= 0x1f200 && cp <= 0x1f251) ||
      (cp >= 0x1f300 && cp <= 0x1f64f) ||
      (cp >= 0x1f680 && cp <= 0x1f6ff) ||
      (cp >= 0x1f900 && cp <= 0x1f9ff) ||
      (cp >= 0x1fa70 && cp <= 0x1faff) ||
      (cp >= 0x20000 && cp <= 0x3fffd)
    );
  }

  function isAmbiguousCodePoint(cp) {
    if (cp < 0xa1) return false;
    return (
      cp === 0xa1 || cp === 0xa4 || cp === 0xa7 || cp === 0xa8 || cp === 0xaa || cp === 0xad || cp === 0xae ||
      (cp >= 0xb0 && cp <= 0xb4) || (cp >= 0xb6 && cp <= 0xba) || (cp >= 0xbc && cp <= 0xbf) ||
      cp === 0xc6 || cp === 0xd0 || cp === 0xd7 || cp === 0xd8 || (cp >= 0xde && cp <= 0xe1) ||
      cp === 0xe6 || (cp >= 0xe8 && cp <= 0xea) || cp === 0xec || cp === 0xed || cp === 0xf0 ||
      cp === 0xf2 || cp === 0xf3 || (cp >= 0xf7 && cp <= 0xfa) || cp === 0xfc || cp === 0xfe ||
      (cp >= 0x391 && cp <= 0x3a9 && cp !== 0x3a2) ||
      (cp >= 0x3b1 && cp <= 0x3c9 && cp !== 0x3c2) ||
      cp === 0x401 || (cp >= 0x410 && cp <= 0x44f) || cp === 0x451 ||
      cp === 0x2010 || (cp >= 0x2013 && cp <= 0x2016) || cp === 0x2018 || cp === 0x2019 ||
      cp === 0x201c || cp === 0x201d || (cp >= 0x2020 && cp <= 0x2022) || (cp >= 0x2024 && cp <= 0x2027) ||
      cp === 0x2030 || cp === 0x2032 || cp === 0x2033 || cp === 0x2035 || cp === 0x203b || cp === 0x203e ||
      cp === 0x20ac || (cp >= 0x2153 && cp <= 0x2189) || (cp >= 0x2190 && cp <= 0x2199) ||
      (cp >= 0x2200 && cp <= 0x22bf) ||
      (cp >= 0x2460 && cp <= 0x254b) || (cp >= 0x2550 && cp <= 0x2573) ||
      (cp >= 0x2580 && cp <= 0x258f) || (cp >= 0x2592 && cp <= 0x2595) ||
      (cp >= 0x25a0 && cp <= 0x25ef) ||
      (cp >= 0x2605 && cp <= 0x26ff) || cp === 0x273d || (cp >= 0x2776 && cp <= 0x277f) ||
      (cp >= 0x2b56 && cp <= 0x2b59) || (cp >= 0x3248 && cp <= 0x324f) ||
      (cp >= 0xe000 && cp <= 0xf8ff) || cp === 0xfffd ||
      (cp >= 0x1f100 && cp <= 0x1f10a) || (cp >= 0x1f110 && cp <= 0x1f12d) ||
      (cp >= 0x1f130 && cp <= 0x1f169) || (cp >= 0x1f170 && cp <= 0x1f18d) ||
      cp === 0x1f18f || cp === 0x1f190 || (cp >= 0x1f19b && cp <= 0x1f1ac)
    );
  }

  function isRegionalIndicator(cp) { return cp >= 0x1f1e6 && cp <= 0x1f1ff; }
  function isSkinToneModifier(cp) { return cp >= 0x1f3fb && cp <= 0x1f3ff; }
  function isEmojiBase(cp) {
    if (cp < 0x203c) return false;
    if (cp >= 0x2c00 && cp < 0x1f000) return false;
    if (cp === 0xfe0e || cp === 0xfe0f || cp === 0x200d) return false;
    if (cp >= 0x1f000 && cp <= 0x1faff) return true;
    return cp === 0x203c || cp === 0x2049 || cp === 0x2122 || cp === 0x2139 ||
      (cp >= 0x2194 && cp <= 0x21aa) || (cp >= 0x231a && cp <= 0x23fa) ||
      cp === 0x24c2 || (cp >= 0x25aa && cp <= 0x27bf) ||
      cp === 0x2934 || cp === 0x2935 || (cp >= 0x2b05 && cp <= 0x2b55) ||
      cp === 0x3030 || cp === 0x303d || cp === 0x3297 || cp === 0x3299;
  }
  function isGraphemeExtend(cp) {
    if (cp === 0x200d || cp === 0x20e3) return true;
    if (cp >= 0x1f3fb && cp <= 0x1f3ff) return true;
    if (cp >= 0xfe00 && cp <= 0xfe0f) return true;
    if (cp >= 0xe0020 && cp <= 0xe007f) return true;
    if (cp >= 0xe0100 && cp <= 0xe01ef) return true;
    return (cp >= 0x300 && cp <= 0x36f) || (cp >= 0x483 && cp <= 0x489) ||
      (cp >= 0x591 && cp <= 0x5bd) || cp === 0x5bf ||
      cp === 0x5c1 || cp === 0x5c2 || cp === 0x5c4 || cp === 0x5c5 || cp === 0x5c7 ||
      (cp >= 0x610 && cp <= 0x61a) || (cp >= 0x64b && cp <= 0x65f) || cp === 0x670 ||
      (cp >= 0x1ab0 && cp <= 0x1aff) || (cp >= 0x1dc0 && cp <= 0x1dff) ||
      (cp >= 0x20d0 && cp <= 0x20ff) || (cp >= 0xfe20 && cp <= 0xfe2f);
  }
  function hangulClass(cp) {
    if ((cp >= 0x1100 && cp <= 0x115f) || (cp >= 0xa960 && cp <= 0xa97c)) return 1; // L
    if ((cp >= 0x1160 && cp <= 0x11a7) || (cp >= 0xd7b0 && cp <= 0xd7c6)) return 2; // V
    if ((cp >= 0x11a8 && cp <= 0x11ff) || (cp >= 0xd7cb && cp <= 0xd7fb)) return 3; // T
    if (cp >= 0xac00 && cp <= 0xd7a3) return ((cp - 0xac00) % 28 === 0) ? 4 : 5; // LV : LVT
    return 0;
  }
  function shouldJoinGrapheme(prevCp, cp, riCount) {
    if (prevCp === 0x0d && cp === 0x0a) return true; // GB3 CRLF
    if (prevCp === 0x0d || prevCp === 0x0a || cp === 0x0d || cp === 0x0a) return false; // GB4/GB5
    if (isGraphemeExtend(cp)) return true; // GB9 (Extend / ZWJ)
    if (prevCp === 0x200d && (isEmojiBase(cp) || isRegionalIndicator(cp))) return true; // GB11
    if (isRegionalIndicator(cp) && (riCount & 1) === 1) return true; // GB12/GB13
    const pH = hangulClass(prevCp);
    if (pH !== 0) {
      const cH = hangulClass(cp);
      if (pH === 1 && (cH === 1 || cH === 2 || cH === 4 || cH === 5)) return true;
      if ((pH === 2 || pH === 4) && (cH === 2 || cH === 3)) return true;
      if ((pH === 3 || pH === 5) && cH === 3) return true;
    }
    return false;
  }

  function codePointDisplayWidth(cp, ambiguousIsNarrow) {
    if (cp < 0x80) return (cp >= 0x20 && cp < 0x7f) ? 1 : 0;
    if (isZeroWidthCodePoint(cp)) return 0;
    if (isWideCodePoint(cp)) return 2;
    if (!ambiguousIsNarrow && isAmbiguousCodePoint(cp)) return 2;
    return 1;
  }

  function createGraphemeState(cp, ambiguousIsNarrow) {
    const w = codePointDisplayWidth(cp, ambiguousIsNarrow);
    const ri = isRegionalIndicator(cp);
    return {
      firstCp: cp,
      lastCp: cp,
      baseWidth: w,
      nonEmojiWidth: w,
      count: 1,
      riCount: ri ? 1 : 0,
      emojiBase: isEmojiBase(cp),
      keycap: cp === 0x20e3,
      regionalIndicator: ri,
      skinTone: isSkinToneModifier(cp),
      zwj: cp === 0x200d,
      vs15: cp === 0xfe0e,
      vs16: cp === 0xfe0f,
    };
  }

  function addToGraphemeState(st, cp, ambiguousIsNarrow) {
    st.lastCp = cp;
    st.count++;
    if (cp === 0x20e3) st.keycap = true;
    if (isRegionalIndicator(cp)) { st.regionalIndicator = true; st.riCount++; }
    if (isSkinToneModifier(cp)) st.skinTone = true;
    if (cp === 0x200d) st.zwj = true;
    if (cp === 0xfe0e) st.vs15 = true;
    if (cp === 0xfe0f) st.vs16 = true;
    const w = codePointDisplayWidth(cp, ambiguousIsNarrow);
    if (w > 0) st.nonEmojiWidth += w;
  }

  function graphemeStateWidth(st) {
    if (st.count === 0) return 0;
    if (st.regionalIndicator && st.riCount >= 2) return 2;
    if (st.keycap) return 2;
    if (st.regionalIndicator) return 1;
    if (st.emojiBase && (st.skinTone || st.zwj)) return 2;
    if (st.vs15 || st.vs16) {
      if (st.baseWidth === 2) return 2;
      if (st.vs16) {
        if (st.firstCp < 0x80) return 1;
        return 2;
      }
      return 1;
    }
    return st.nonEmojiWidth;
  }

  bunApi.stringWidth = function stringWidth(str, opts) {
    if (typeof str !== 'string' || str.length === 0) return 0;
    const countAnsi = Boolean(opts && opts.countAnsiEscapeCodes === true);
    const ambiguousIsNarrow = opts && opts.ambiguousIsNarrow !== undefined ? Boolean(opts.ambiguousIsNarrow) : true;
    let width = 0;
    let st = null;
    const len = str.length;
    for (let i = 0; i < len;) {
      if (!countAnsi) {
        const ansi = scanAnsiSequence(str, i);
        if (ansi) { i = ansi.end; continue; }
      }
      const cp = str.codePointAt(i);
      const step = cp > 0xffff ? 2 : 1;
      if (st === null) {
        st = createGraphemeState(cp, ambiguousIsNarrow);
      } else if (shouldJoinGrapheme(st.lastCp, cp, st.riCount)) {
        addToGraphemeState(st, cp, ambiguousIsNarrow);
      } else {
        width += graphemeStateWidth(st);
        st = createGraphemeState(cp, ambiguousIsNarrow);
      }
      i += step;
    }
    if (st !== null) width += graphemeStateWidth(st);
    return width;
  };

  function hashBytes(input) {
    if (ArrayBuffer.isView(input)) return new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
    if (input instanceof ArrayBuffer) return new Uint8Array(input);
    const blob = blobBytes(input);
    if (blob) return blob;
    if (input === undefined || input === null) throw new TypeError('data must be a string, ArrayBuffer, ArrayBufferView or Blob');
    return Buffer.from(String(input), 'utf8');
  }
  function hashWith(algorithm, wide) {
    return (input, seed = 0) => {
      const bits = BigInt.asUintN(64, typeof seed === 'bigint' ? seed : BigInt(Math.trunc(Number(seed)) || 0));
      const [low, high] = nativeBunHash(algorithm, hashBytes(input), Number(bits & 0xffffffffn), Number(bits >> 32n));
      return wide ? (BigInt(high) << 32n) | BigInt(low) : low;
    };
  }
  const bunHash = hashWith(0, true);
  bunHash.wyhash = hashWith(0, true);
  bunHash.adler32 = hashWith(2, false);
  bunHash.crc32 = hashWith(1, false);
  bunHash.cityHash32 = hashWith(3, false);
  bunHash.cityHash64 = hashWith(4, true);
  bunHash.xxHash32 = hashWith(7, false);
  bunHash.xxHash64 = hashWith(8, true);
  bunHash.xxHash3 = hashWith(9, true);
  bunHash.murmur32v2 = hashWith(10, false);
  bunHash.murmur32v3 = hashWith(5, false);
  bunHash.murmur64v2 = hashWith(6, true);
  bunHash.rapidhash = hashWith(11, true);
  bunApi.hash = bunHash;

  // Bun.CryptoHasher backed by native Zig std.crypto
  const HASH_BYTE_LENGTHS = {
    md4: 16, md5: 16, sha1: 20, 'sha-1': 20, sha224: 28, 'sha-224': 28,
    sha256: 32, 'sha-256': 32, sha384: 48, 'sha-384': 48,
    sha512: 64, 'sha-512': 64, 'sha512-256': 32, sha512_256: 32,
    'sha3-256': 32, 'sha3-384': 48, 'sha3-512': 64,
    blake2b512: 64, blake2s256: 32,
  };
  bunApi.CryptoHasher = class CryptoHasher {
    constructor(algorithm, hmacKey) {
      this._alg = String(algorithm);
      this._inner = hmacKey !== undefined && hmacKey !== null
        ? cryptoApi.createHmac(this._alg, hmacKey)
        : cryptoApi.createHash(this._alg);
    }
    get byteLength() {
      return HASH_BYTE_LENGTHS[this._alg.toLowerCase()] || 32;
    }
    update(data, encoding) {
      const input = (data instanceof ArrayBuffer || (typeof SharedArrayBuffer === 'function' && data instanceof SharedArrayBuffer))
        ? new Uint8Array(data)
        : data;
      this._inner.update(input, encoding);
      return this;
    }
    digest(encoding) {
      if (encoding === undefined) return new Uint8Array(this._inner.digest());
      if (encoding instanceof Uint8Array) {
        const res = this._inner.digest();
        encoding.set(res.subarray(0, encoding.length));
        return encoding;
      }
      return this._inner.digest(encoding);
    }
    copy() {
      const c = Object.create(CryptoHasher.prototype);
      c._alg = this._alg;
      c._inner = this._inner.copy();
      return c;
    }
    static hash(algorithm, data, encoding) {
      return new CryptoHasher(algorithm).update(data).digest(encoding);
    }
  };

  // Bun.MD4, MD5, SHA1, SHA224, SHA256, SHA384, SHA512, SHA512_256
  for (const [clsName, algName, byteLen] of [
    ['MD4', 'md4', 16],
    ['MD5', 'md5', 16],
    ['SHA1', 'sha1', 20],
    ['SHA224', 'sha224', 28],
    ['SHA256', 'sha256', 32],
    ['SHA384', 'sha384', 48],
    ['SHA512', 'sha512', 64],
    ['SHA512_256', 'sha512-256', 32],
  ]) {
    const HashClass = class {
      constructor() {
        this._h = new bunApi.CryptoHasher(algName);
      }
      get byteLength() { return byteLen; }
      update(data, encoding) { this._h.update(data, encoding); return this; }
      digest(encoding) { return this._h.digest(encoding); }
      static hash(data, encoding) { return bunApi.CryptoHasher.hash(algName, data, encoding); }
    };
    Object.defineProperty(HashClass, 'name', { value: clsName, configurable: true });
    Object.defineProperty(HashClass, 'byteLength', { value: byteLen, configurable: true });
    bunApi[clsName] = HashClass;
  }

  // Bun.JSONC (single-pass O(N) JSON with // and /* */ comments, trailing commas, and depth guard)
  bunApi.JSONC = {
    parse(text) {
      if (typeof text !== 'string') {
        throw new TypeError('Bun.JSONC.parse requires a string argument');
      }
      const len = text.length;
      const parts = [];
      let segStart = 0;
      let i = 0;
      let depth = 0;
      const MAX_JSONC_DEPTH = 1024;
      while (i < len) {
        const c = text.charCodeAt(i);
        if (c === 34) { // '"'
          i++;
          while (i < len) {
            const sc = text.charCodeAt(i);
            if (sc === 92) { i += 2; continue; } // '\\'
            if (sc === 34) { i++; break; }
            i++;
          }
          continue;
        }
        if (c === 47 && i + 1 < len) { // '/'
          const next = text.charCodeAt(i + 1);
          if (next === 47) { // '//'
            if (i > segStart) parts.push(text.slice(segStart, i));
            i += 2;
            while (i < len) {
              const cc = text.charCodeAt(i);
              if (cc === 10 || cc === 13) break;
              i++;
            }
            segStart = i;
            continue;
          }
          if (next === 42) { // '/*'
            if (i > segStart) parts.push(text.slice(segStart, i));
            i += 2;
            let closed = false;
            while (i + 1 < len) {
              if (text.charCodeAt(i) === 42 && text.charCodeAt(i + 1) === 47) {
                i += 2;
                closed = true;
                break;
              }
              i++;
            }
            if (!closed) throw new SyntaxError('JSONC Parse error: Unterminated block comment');
            parts.push(' ');
            segStart = i;
            continue;
          }
        }
        if (c === 123 || c === 91) { // '{' or '['
          depth++;
          if (depth > MAX_JSONC_DEPTH) {
            throw new RangeError('JSONC Parse error: Maximum nesting depth exceeded');
          }
          i++;
          continue;
        }
        if (c === 125 || c === 93) { // '}' or ']'
          if (depth > 0) depth--;
          i++;
          continue;
        }
        if (c === 44) { // ',' - look ahead past whitespace & comments for '}' or ']'
          let k = i + 1;
          while (k < len) {
            const kc = text.charCodeAt(k);
            if (kc === 32 || kc === 9 || kc === 10 || kc === 13) { k++; continue; }
            if (kc === 47 && k + 1 < len) {
              const kn = text.charCodeAt(k + 1);
              if (kn === 47) {
                k += 2;
                while (k < len && text.charCodeAt(k) !== 10 && text.charCodeAt(k) !== 13) k++;
                continue;
              }
              if (kn === 42) {
                k += 2;
                let closed = false;
                while (k + 1 < len) {
                  if (text.charCodeAt(k) === 42 && text.charCodeAt(k + 1) === 47) { k += 2; closed = true; break; }
                  k++;
                }
                if (!closed) throw new SyntaxError('JSONC Parse error: Unterminated block comment');
                continue;
              }
            }
            break;
          }
          if (k < len && (text.charCodeAt(k) === 125 || text.charCodeAt(k) === 93)) {
            if (i > segStart) parts.push(text.slice(segStart, i));
            i++;
            segStart = i;
            continue;
          }
        }
        i++;
      }
      if (segStart < len) parts.push(text.slice(segStart));
      const cleaned = parts.length === 1 ? parts[0] : parts.join('');
      return JSON.parse(cleaned);
    },
  };

  // Compression helpers
  bunApi.gzipSync = function gzipSync(data) {
    return new Uint8Array(zlibApi.gzipSync(data));
  };
  bunApi.gunzipSync = function gunzipSync(data) {
    return new Uint8Array(zlibApi.gunzipSync(data));
  };
  if (zlibApi.deflateRawSync) {
    bunApi.deflateSync = function deflateSync(data) {
      return new Uint8Array(zlibApi.deflateRawSync(data));
    };
  }
  if (zlibApi.inflateRawSync) {
    bunApi.inflateSync = function inflateSync(data) {
      return new Uint8Array(zlibApi.inflateRawSync(data));
    };
  }
  if (typeof zlibApi.zstdCompressSync === 'function') {
    const validateBunZstdOptions = (options) => {
      if (options === undefined || options === null) return undefined;
      if (typeof options !== 'object') {
        const err = new TypeError('options must be an object');
        err.code = 'ERR_INVALID_ARG_TYPE';
        throw err;
      }
      if (options.level !== undefined) {
        const raw = Number(options.level);
        const lvl = Number.isFinite(raw) ? Math.trunc(raw) : NaN;
        if (!Number.isFinite(lvl) || lvl < 1 || lvl > 22) {
          const err = new TypeError('Compression level must be between 1 and 22');
          err.code = 'ERR_INVALID_ARG_TYPE';
          throw err;
        }
        return { params: { 100: lvl } };
      }
      return undefined;
    };
    const mapBunZstdDecompressError = (err) => {
      if (err && (err.code === 'ERR_INVALID_ARG_TYPE' || err.code === 'ERR_BUFFER_TOO_LARGE')) return err;
      const reason = err && err.code === 'ZSTD_error_prefix_unknown'
        ? 'InvalidZstdData'
        : 'ZstdDecompressionError';
      const out = new Error(`Decompression failed: ${reason}`);
      out.code = 'ERR_ZSTD';
      return out;
    };
    const ensureBunBuffer = (buf) => (Buffer.isBuffer(buf) ? buf : Buffer.from(buf));
    bunApi.zstdCompressSync = function zstdCompressSync(data, options) {
      const normalized = validateBunZstdOptions(options);
      return ensureBunBuffer(zlibApi.zstdCompressSync(data, normalized));
    };
    bunApi.zstdDecompressSync = function zstdDecompressSync(data) {
      try {
        return ensureBunBuffer(zlibApi.zstdDecompressSync(data));
      } catch (err) {
        throw mapBunZstdDecompressError(err);
      }
    };
    bunApi.zstdCompress = function zstdCompress(data, options) {
      const normalized = validateBunZstdOptions(options);
      return new Promise((resolve, reject) => {
        zlibApi.zstdCompress(data, normalized, (err, buf) => (err ? reject(err) : resolve(ensureBunBuffer(buf))));
      });
    };
    bunApi.zstdDecompress = function zstdDecompress(data) {
      return new Promise((resolve, reject) => {
        zlibApi.zstdDecompress(data, (err, buf) => (err ? reject(mapBunZstdDecompressError(err)) : resolve(ensureBunBuffer(buf))));
      });
    };
  }

  // Bun.Archive (POSIX USTAR / PAX / GNU LongName TAR + optional gzip)
  const textEncArchive = typeof TextEncoder === 'function'
    ? new TextEncoder()
    : { encode(s) { return new Uint8Array(Buffer.from(String(s), 'utf8')); } };
  const textDecArchive = typeof TextDecoder === 'function'
    ? new TextDecoder()
    : { decode(b) { return Buffer.from(b).toString('utf8'); } };
  function tarWriteOctal(buf, offset, length, value) {
    const str = Math.max(0, Math.floor(value)).toString(8).padStart(length - 1, '0');
    const start = str.length > length - 1 ? str.length - (length - 1) : 0;
    for (let i = 0; i < length - 1; i++) buf[offset + i] = str.charCodeAt(start + i);
    buf[offset + length - 1] = 0;
  }
  function tarReadOctal(buf, offset, length) {
    let s = '';
    for (let i = 0; i < length; i++) {
      const b = buf[offset + i];
      if (b === 0) break;
      s += String.fromCharCode(b);
    }
    const trimmed = s.trim();
    return trimmed ? parseInt(trimmed, 8) : 0;
  }
  function tarReadString(buf, offset, length) {
    let end = offset;
    const max = offset + length;
    while (end < max && buf[end] !== 0) end++;
    return textDecArchive.decode(buf.subarray(offset, end));
  }
  function tarMakeHeader(name, size, typeFlag, mode, mtimeSec) {
    const hdr = new Uint8Array(512);
    const nameBytes = textEncArchive.encode(name);
    if (nameBytes.length <= 100) {
      hdr.set(nameBytes, 0);
    } else {
      const slash = name.lastIndexOf('/', 155);
      if (slash > 0 && name.length - slash - 1 <= 100) {
        hdr.set(textEncArchive.encode(name.slice(slash + 1)), 0);
        hdr.set(textEncArchive.encode(name.slice(0, slash)), 345);
      } else {
        hdr.set(nameBytes.subarray(0, 100), 0);
      }
    }
    tarWriteOctal(hdr, 100, 8, mode !== undefined ? mode : (typeFlag === 53 ? 0o755 : 0o644));
    tarWriteOctal(hdr, 108, 8, 0);
    tarWriteOctal(hdr, 116, 8, 0);
    tarWriteOctal(hdr, 124, 12, size);
    tarWriteOctal(hdr, 136, 12, mtimeSec !== undefined ? mtimeSec : Math.floor(Date.now() / 1000));
    for (let i = 148; i < 156; i++) hdr[i] = 32;
    hdr[156] = typeFlag;
    hdr.set(textEncArchive.encode('ustar\0'), 257);
    hdr.set(textEncArchive.encode('00'), 263);
    let sum = 0;
    for (let i = 0; i < 512; i++) sum += hdr[i];
    const chk = sum.toString(8).padStart(6, '0');
    for (let i = 0; i < 6; i++) hdr[148 + i] = chk.charCodeAt(i);
    hdr[154] = 0;
    hdr[155] = 32;
    return hdr;
  }
  function tarEncodeEntries(entries) {
    const chunks = [];
    let total = 0;
    const push = (u8) => { chunks.push(u8); total += u8.byteLength; };
    for (const [rawName, data] of entries) {
      const name = String(rawName).replace(/^\/+/, '');
      const nameBytes = textEncArchive.encode(name);
      if (nameBytes.length > 100) {
        const rec = `path=${name}\n`;
        const recLenBase = textEncArchive.encode(rec).length;
        let lenStr = String(recLenBase + 2);
        while (lenStr.length + 1 + recLenBase !== Number(lenStr)) {
          lenStr = String(lenStr.length + 1 + recLenBase);
        }
        const paxData = textEncArchive.encode(`${lenStr} ${rec}`);
        push(tarMakeHeader('PaxHeader/' + name.slice(-80), paxData.byteLength, 120, 0o644));
        push(paxData);
        const padPax = (512 - (paxData.byteLength % 512)) % 512;
        if (padPax) push(new Uint8Array(padPax));
      }
      push(tarMakeHeader(name, data.byteLength, 48, 0o644));
      if (data.byteLength > 0) {
        push(data);
        const pad = (512 - (data.byteLength % 512)) % 512;
        if (pad) push(new Uint8Array(pad));
      }
    }
    // 1024 bytes EOF zero blocks + pad to 10240-byte blocking factor if smaller
    push(new Uint8Array(1024));
    const rem = total % 10240;
    if (rem !== 0) push(new Uint8Array(10240 - rem));
    const out = new Uint8Array(total);
    let pos = 0;
    for (const c of chunks) { out.set(c, pos); pos += c.byteLength; }
    return out;
  }
  function tarDecodeEntries(rawBytes) {
    let data = rawBytes;
    if (data.byteLength >= 2 && data[0] === 0x1f && data[1] === 0x8b && zlibApi && typeof zlibApi.gunzipSync === 'function') {
      data = new Uint8Array(zlibApi.gunzipSync(data));
    }
    if (data.byteLength === 0) return [];
    if (data.byteLength < 512) {
      throw new Error('Invalid or truncated tar archive');
    }
    const entries = [];
    let offset = 0;
    let nextLongName = null;
    let paxPath = null;
    while (offset + 512 <= data.byteLength) {
      const hdr = data.subarray(offset, offset + 512);
      let allZero = true;
      for (let i = 0; i < 512; i++) { if (hdr[i] !== 0) { allZero = false; break; } }
      if (allZero) break;
      const storedChk = tarReadOctal(hdr, 148, 8);
      let uSum = 0;
      let sSum = 0;
      for (let i = 0; i < 512; i++) {
        const b = (i >= 148 && i < 156) ? 32 : hdr[i];
        uSum += b;
        sSum += (b > 127 ? b - 256 : b);
      }
      if (!Number.isFinite(storedChk) || (storedChk !== uSum && storedChk !== sSum)) {
        throw new Error('Invalid tar archive header checksum');
      }
      offset += 512;
      const typeFlag = hdr[156];
      const size = tarReadOctal(hdr, 124, 12);
      if (!Number.isFinite(size) || size < 0 || offset + size > data.byteLength) {
        throw new Error('Truncated tar archive entry');
      }
      const mtime = tarReadOctal(hdr, 136, 12);
      const content = data.slice(offset, offset + size);
      offset += Math.ceil(size / 512) * 512;
      if (typeFlag === 76) { // GNU LongName 'L'
        nextLongName = tarReadString(content, 0, content.byteLength);
        continue;
      }
      if (typeFlag === 120 || typeFlag === 103) { // PAX extended header 'x' / 'g'
        const txt = textDecArchive.decode(content);
        let p = 0;
        while (p < txt.length) {
          const sp = txt.indexOf(' ', p);
          if (sp < 0) break;
          const recLen = parseInt(txt.slice(p, sp), 10);
          if (!recLen || recLen <= 0) break;
          const line = txt.slice(sp + 1, p + recLen - 1);
          if (line.startsWith('path=')) paxPath = line.slice(5);
          p += recLen;
        }
        continue;
      }
      let name = tarReadString(hdr, 0, 100);
      const prefix = tarReadString(hdr, 345, 155);
      if (prefix) name = `${prefix}/${name}`;
      if (nextLongName !== null) { name = nextLongName; nextLongName = null; }
      if (paxPath !== null) { name = paxPath; paxPath = null; }
      const isDir = typeFlag === 53 || name.endsWith('/');
      if (!isDir && (typeFlag === 0 || typeFlag === 48)) {
        entries.push({ name: name.replace(/^\.\//, ''), data: content, mtimeMs: mtime * 1000 });
      }
    }
    return entries;
  }
  async function toArchiveBytes(val) {
    if (typeof val === 'string') return textEncArchive.encode(val);
    if (val instanceof Uint8Array) return new Uint8Array(val.buffer, val.byteOffset, val.byteLength).slice();
    if (val instanceof ArrayBuffer) return new Uint8Array(val).slice();
    if (ArrayBuffer.isView(val)) return new Uint8Array(val.buffer, val.byteOffset, val.byteLength).slice();
    if (val && typeof val.arrayBuffer === 'function') return new Uint8Array(await val.arrayBuffer());
    return textEncArchive.encode(String(val));
  }
  function snapshotArchiveInput(input) {
    if (input instanceof Uint8Array) return new Uint8Array(input.buffer, input.byteOffset, input.byteLength).slice();
    if (input instanceof ArrayBuffer) return new Uint8Array(input).slice();
    if (ArrayBuffer.isView(input)) return new Uint8Array(input.buffer, input.byteOffset, input.byteLength).slice();
    if (input && typeof input.arrayBuffer === 'function') return input;
    const snap = new Map();
    const iter = input instanceof Map ? input.entries() : Object.entries(input);
    for (const [k, v] of iter) {
      if (v instanceof Uint8Array) snap.set(k, new Uint8Array(v.buffer, v.byteOffset, v.byteLength).slice());
      else if (v instanceof ArrayBuffer) snap.set(k, new Uint8Array(v).slice());
      else if (ArrayBuffer.isView(v)) snap.set(k, new Uint8Array(v.buffer, v.byteOffset, v.byteLength).slice());
      else snap.set(k, v);
    }
    return snap;
  }
  bunApi.Archive = class Archive {
    constructor(input, options) {
      if (arguments.length < 1 || input === null || typeof input !== 'object') {
        throw new TypeError('Bun.Archive expects an entries object or binary archive data');
      }
      const opts = (options && typeof options === 'object') ? options : {};
      if (opts.level !== undefined) {
        const lvl = opts.level;
        if (typeof lvl !== 'number' || !Number.isInteger(lvl) || lvl < 1 || lvl > 12) {
          throw new RangeError(`Invalid gzip compression level: ${lvl} (must be 1-12)`);
        }
      }
      this._input = snapshotArchiveInput(input);
      this._options = opts;
    }
    async _materialize() {
      const inp = this._input;
      let raw;
      if (inp instanceof Uint8Array || inp instanceof ArrayBuffer || ArrayBuffer.isView(inp) || (inp && typeof inp.arrayBuffer === 'function')) {
        raw = await toArchiveBytes(inp);
      } else if (inp && typeof inp === 'object') {
        const list = [];
        const iter = inp instanceof Map ? inp.entries() : Object.entries(inp);
        for (const [name, value] of iter) {
          list.push([name, await toArchiveBytes(value)]);
        }
        raw = tarEncodeEntries(list);
      } else {
        throw new TypeError('Bun.Archive expects an entries object or binary archive data');
      }
      const compress = this._options.compress;
      if (compress === 'gzip' || (compress && typeof compress === 'object')) {
        if (!(raw.byteLength >= 2 && raw[0] === 0x1f && raw[1] === 0x8b)) {
          const reqLevel = this._options.level;
          if (reqLevel === 1) {
            const crcVal = (zlibApi && typeof zlibApi.crc32 === 'function') ? (zlibApi.crc32(raw) >>> 0) : (() => {
              let c = 0xffffffff;
              for (let i = 0; i < raw.byteLength; i++) {
                c ^= raw[i];
                for (let b = 0; b < 8; b++) c = (c & 1) ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
              }
              return (c ^ 0xffffffff) >>> 0;
            })();
            const maxBlk = 65535;
            const nBlks = Math.max(1, Math.ceil(raw.byteLength / maxBlk));
            const out = new Uint8Array(10 + raw.byteLength + nBlks * 5 + 8);
            out.set([0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0xff], 0);
            let op = 10;
            let ip = 0;
            for (let bi = 0; bi < nBlks; bi++) {
              const blen = Math.min(maxBlk, raw.byteLength - ip);
              const isLast = (bi === nBlks - 1) ? 1 : 0;
              out[op++] = isLast;
              out[op++] = blen & 0xff;
              out[op++] = (blen >>> 8) & 0xff;
              const nlen = (~blen) & 0xffff;
              out[op++] = nlen & 0xff;
              out[op++] = (nlen >>> 8) & 0xff;
              if (blen > 0) { out.set(raw.subarray(ip, ip + blen), op); op += blen; ip += blen; }
            }
            out[op++] = crcVal & 0xff;
            out[op++] = (crcVal >>> 8) & 0xff;
            out[op++] = (crcVal >>> 16) & 0xff;
            out[op++] = (crcVal >>> 24) & 0xff;
            const isz = raw.byteLength >>> 0;
            out[op++] = isz & 0xff;
            out[op++] = (isz >>> 8) & 0xff;
            out[op++] = (isz >>> 16) & 0xff;
            out[op++] = (isz >>> 24) & 0xff;
            raw = out;
          } else {
            raw = new Uint8Array(zlibApi.gzipSync(raw));
          }
        }
      }
      return raw;
    }
    async bytes() {
      return await this._materialize();
    }
    async blob() {
      const b = await this._materialize();
      return new Blob([b]);
    }
    async files(pattern) {
      if (pattern !== undefined && typeof pattern !== 'string' && !Array.isArray(pattern)) {
        throw new TypeError('Archive.files() pattern must be a string or array of strings');
      }
      const raw = await this._materialize();
      const entries = tarDecodeEntries(raw);
      const map = new Map();
      const matchesArchiveGlob = (globOpt) => {
        if (globOpt === undefined || globOpt === null || typeof bunApi.Glob !== 'function') return null;
        const rawList = Array.isArray(globOpt) ? globOpt : (typeof globOpt === 'string' ? [globOpt] : null);
        if (!rawList || rawList.length === 0) return null;
        const pos = [];
        const neg = [];
        for (let i = 0; i < rawList.length; i++) {
          const p = String(rawList[i]);
          if (p.startsWith('!')) neg.push(new bunApi.Glob(p.slice(1)));
          else pos.push(new bunApi.Glob(p));
        }
        return (name) => {
          const norm = name.replace(/^\.\//, '');
          const posOk = pos.length === 0 || pos.some(g => g.match(name) || g.match(norm));
          if (!posOk) return false;
          if (neg.some(g => g.match(name) || g.match(norm))) return false;
          return true;
        };
      };
      const matcherFn = matchesArchiveGlob(pattern);
      for (const entry of entries) {
        if (matcherFn && !matcherFn(entry.name)) continue;
        map.set(entry.name, new File([entry.data], entry.name, { lastModified: entry.mtimeMs || Date.now() }));
      }
      return map;
    }
    async extract(targetDir, options) {
      if (arguments.length < 1 || typeof targetDir !== 'string' || targetDir.length === 0) {
        throw new TypeError('Archive.extract() requires a non-empty target directory path');
      }
      const raw = await this._materialize();
      const entries = tarDecodeEntries(raw);
      const base = posixPath.resolve(String(targetDir));
      fs.mkdirSync(base, { recursive: true });
      const pattern = options && typeof options === 'object' ? options.glob : undefined;
      const rawGlobList = Array.isArray(pattern) ? pattern : (typeof pattern === 'string' ? [pattern] : null);
      let posGlobs = null;
      let negGlobs = null;
      if (rawGlobList && rawGlobList.length > 0 && typeof bunApi.Glob === 'function') {
        posGlobs = [];
        negGlobs = [];
        for (let i = 0; i < rawGlobList.length; i++) {
          const p = String(rawGlobList[i]);
          if (p.startsWith('!')) negGlobs.push(new bunApi.Glob(p.slice(1)));
          else posGlobs.push(new bunApi.Glob(p));
        }
      }
      let count = 0;
      for (const entry of entries) {
        if (posGlobs) {
          const norm = entry.name.replace(/^\.\//, '');
          const posOk = posGlobs.length === 0 || posGlobs.some(g => g.match(entry.name) || g.match(norm));
          if (!posOk || negGlobs.some(g => g.match(entry.name) || g.match(norm))) continue;
        }
        const clean = entry.name.replace(/^\/+/, '');
        if (clean.length > 4096) continue;
        const dest = posixPath.resolve(base, clean);
        if (dest.length > 4096) continue;
        if (dest !== base && !dest.startsWith(base + posixPath.sep)) {
          throw new Error(`Refusing to extract path outside target directory: ${entry.name}`);
        }
        fs.mkdirSync(posixPath.dirname(dest), { recursive: true });
        fs.writeFileSync(dest, entry.data);
        count++;
      }
      return count;
    }
    static async write(targetPath, input, options) {
      const archive = input instanceof Archive ? input : new Archive(input, options);
      const bytes = await archive.bytes();
      fs.writeFileSync(String(targetPath), bytes);
    }
  };

  // Timing helpers
  bunApi.sleep = function sleep(ms) {
    let delay = ms instanceof Date ? (ms.getTime() - Date.now()) : Number(ms);
    if (Number.isNaN(delay) || delay <= 0) delay = 0;
    else if (delay > 2147483647) delay = 2147483647;
    return new Promise(resolve => timers.setTimeout(resolve, delay));
  };
  bunApi.sleepSync = function sleepSync(ms) {
    if (arguments.length < 1) {
      const err = new TypeError("Not enough arguments to 'sleepSync'. Expected 1, got 0.");
      err.code = 'ERR_MISSING_ARGS';
      throw err;
    }
    if (typeof ms !== 'number') {
      const err = new TypeError("Expected milliseconds to be a number for 'sleepSync'.");
      err.code = 'ERR_INVALID_ARG_TYPE';
      throw err;
    }
    if (Number.isNaN(ms) || ms === 0) return;
    if (ms < 0) {
      const err = new TypeError(`argument to sleepSync must not be negative, got ${ms}`);
      err.code = 'ERR_INVALID_ARG_TYPE';
      throw err;
    }
    if (typeof globalThis.__home_tool_sleep_sync === 'function') {
      globalThis.__home_tool_sleep_sync(ms);
      return;
    }
    const end = performance.now() + ms;
    while (performance.now() < end) {}
  };
  bunApi.nanoseconds = function nanoseconds() {
    return Math.round(performance.now() * 1e6);
  };

  // PATH executable lookup
  bunApi.which = function which(bin, opts) {
    if (typeof bin !== 'string' || bin.length === 0) return null;
    if (bin.length > 4096) throw new Error('bin path is too long');
    const cwd = (opts && opts.cwd) || process.cwd();
    const pathEnv = (opts && typeof opts.PATH === 'string') ? opts.PATH : (process.env.PATH || '');
    if (bin.includes('/')) {
      const resolved = posixPath.resolve(cwd, bin);
      try {
        fs.accessSync(resolved, fs.constants.X_OK);
        const st = fs.statSync(resolved);
        return st.isFile() ? resolved : null;
      } catch { return null; }
    }
    for (const dir of pathEnv.split(':')) {
      if (!dir) continue;
      const candidate = posixPath.join(dir, bin);
      try {
        fs.accessSync(candidate, fs.constants.X_OK);
        const st = fs.statSync(candidate);
        if (st.isFile()) return candidate;
      } catch {}
    }
    return null;
  };

  bunApi.pathToFileURL = urlApi.pathToFileURL;
  bunApi.fileURLToPath = urlApi.fileURLToPath;
  bunApi.inspect = inspectMod ? inspectMod.bunInspect : function inspect(val, opts) { return inspectValue(val, opts, 0, null); };
  bunApi.inspect.custom = Symbol.for('nodejs.util.inspect.custom');

  // Bun.semver (order + satisfies)
  function parseSemver(v) {
    const m = /^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$/.exec(String(v).trim());
    if (!m) return null;
    return {
      major: Number(m[1]), minor: Number(m[2]), patch: Number(m[3]),
      pre: m[4] ? m[4].split('.').map(p => /^\d+$/.test(p) ? Number(p) : p) : [],
    };
  }
  function parsePartialSemver(v) {
    const m = /^v?(\d+)(?:\.(\d+|x|X|\*))?(?:\.(\d+|x|X|\*))?(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$/.exec(String(v).trim());
    if (!m) return null;
    const hasMinor = m[2] !== undefined && m[2] !== 'x' && m[2] !== 'X' && m[2] !== '*';
    const hasPatch = hasMinor && m[3] !== undefined && m[3] !== 'x' && m[3] !== 'X' && m[3] !== '*';
    return {
      major: Number(m[1]),
      minor: hasMinor ? Number(m[2]) : 0,
      patch: hasPatch ? Number(m[3]) : 0,
      hasMinor,
      hasPatch,
      pre: m[4] ? m[4].split('.').map(p => /^\d+$/.test(p) ? Number(p) : p) : [],
    };
  }
  function formatSemverObj(p) {
    return `${p.major}.${p.minor}.${p.patch}${p.pre.length ? '-' + p.pre.join('.') : ''}`;
  }
  function compareSemver(a, b) {
    const pa = parseSemver(a), pb = parseSemver(b);
    if (!pa || !pb) return 0;
    if (pa.major !== pb.major) return pa.major < pb.major ? -1 : 1;
    if (pa.minor !== pb.minor) return pa.minor < pb.minor ? -1 : 1;
    if (pa.patch !== pb.patch) return pa.patch < pb.patch ? -1 : 1;
    if (pa.pre.length === 0 && pb.pre.length === 0) return 0;
    if (pa.pre.length === 0) return 1;
    if (pb.pre.length === 0) return -1;
    const len = Math.max(pa.pre.length, pb.pre.length);
    for (let i = 0; i < len; i++) {
      if (i >= pa.pre.length) return -1;
      if (i >= pb.pre.length) return 1;
      const x = pa.pre[i], y = pb.pre[i];
      if (x === y) continue;
      if (typeof x === 'number' && typeof y === 'number') return x < y ? -1 : 1;
      if (typeof x === 'number') return -1;
      if (typeof y === 'number') return 1;
      return x < y ? -1 : 1;
    }
    return 0;
  }
  function matchSingleConstraint(ver, token) {
    token = token.trim();
    if (!token || token === '*' || token === 'x' || token === 'X') return true;
    const pv = parseSemver(ver);
    if (!pv) return false;
    if (token.startsWith('>=')) {
      const p = parsePartialSemver(token.slice(2));
      return p ? compareSemver(ver, formatSemverObj(p)) >= 0 : false;
    }
    if (token.startsWith('<=')) {
      const p = parsePartialSemver(token.slice(2));
      if (!p) return false;
      if (!p.hasMinor) return compareSemver(ver, `${p.major + 1}.0.0`) < 0;
      if (!p.hasPatch) return compareSemver(ver, `${p.major}.${p.minor + 1}.0`) < 0;
      return compareSemver(ver, formatSemverObj(p)) <= 0;
    }
    if (token.startsWith('>')) {
      const p = parsePartialSemver(token.slice(1));
      if (!p) return false;
      if (!p.hasMinor) return compareSemver(ver, `${p.major + 1}.0.0`) >= 0;
      if (!p.hasPatch) return compareSemver(ver, `${p.major}.${p.minor + 1}.0`) >= 0;
      return compareSemver(ver, formatSemverObj(p)) > 0;
    }
    if (token.startsWith('<')) {
      const p = parsePartialSemver(token.slice(1));
      return p ? compareSemver(ver, formatSemverObj(p)) < 0 : false;
    }
    if (token.startsWith('=')) {
      const p = parsePartialSemver(token.slice(1));
      if (!p) return false;
      if (!p.hasMinor) return pv.major === p.major;
      if (!p.hasPatch) return pv.major === p.major && pv.minor === p.minor;
      return compareSemver(ver, formatSemverObj(p)) === 0;
    }
    if (token.startsWith('^')) {
      const base = parsePartialSemver(token.slice(1));
      if (!base) return false;
      if (compareSemver(ver, formatSemverObj(base)) < 0) return false;
      const upper = base.major > 0 ? `${base.major + 1}.0.0`
        : !base.hasMinor ? `${base.major + 1}.0.0`
        : base.minor > 0 || !base.hasPatch ? `0.${base.minor + 1}.0`
        : `0.0.${base.patch + 1}`;
      return compareSemver(ver, upper) < 0;
    }
    if (token.startsWith('~')) {
      const base = parsePartialSemver(token.slice(1));
      if (!base) return false;
      if (compareSemver(ver, formatSemverObj(base)) < 0) return false;
      const upper = !base.hasMinor ? `${base.major + 1}.0.0` : `${base.major}.${base.minor + 1}.0`;
      return compareSemver(ver, upper) < 0;
    }
    const exact = parsePartialSemver(token);
    if (!exact) return false;
    if (!exact.hasMinor) return pv.major === exact.major;
    if (!exact.hasPatch) return pv.major === exact.major && pv.minor === exact.minor;
    return compareSemver(ver, formatSemverObj(exact)) === 0;
  }
  bunApi.semver = {
    order: compareSemver,
    satisfies(version, range) {
      if (!parseSemver(version)) return false;
      const rangeStr = String(range).trim();
      if (!rangeStr) return true;
      return rangeStr.split('||').some(branch => {
        const normalized = branch.trim().replace(/([<>]=?|[=^~])\s+/g, '$1');
        if (!normalized) return true;
        return normalized.split(/\s+/).every(tok => matchSingleConstraint(version, tok));
      });
    },
  };

  // Bun.JSONL (streaming & full JSON Lines parser supporting strings & Uint8Arrays with zero-copy byte scanning)
  const MAX_JSONL_DEPTH = 1024;
  function jsonlCodeAt(src, isBytes, i) {
    return isBytes ? src[i] : src.charCodeAt(i);
  }
  function jsonlIsWs(c) {
    return c === 32 || c === 9 || c === 10 || c === 13;
  }
  function jsonlIsHex(c) {
    return (c >= 48 && c <= 57) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102);
  }
  // Iterative JSON value boundary scanner: returns { status: 'ok'|'incomplete'|'error', end }
  function jsonlScanValue(src, isBytes, pos, end) {
    // Container stack entries: 1 = object expecting key or '}', 2 = object expecting ':', 3 = object expecting value, 4 = object expecting ',' or '}', 5 = array expecting value or ']', 6 = array expecting ',' or ']'
    const stack = [];
    let i = pos;
    const scanString = () => {
      i++; // skip opening '"'
      while (i < end) {
        const c = jsonlCodeAt(src, isBytes, i);
        if (c === 34) { i++; return 0; } // ok
        if (c < 32) return 2; // unescaped control char -> error
        if (c === 92) { // '\\'
          i++;
          if (i >= end) return 1; // incomplete
          const esc = jsonlCodeAt(src, isBytes, i);
          if (esc === 34 || esc === 92 || esc === 47 || esc === 98 || esc === 102 || esc === 110 || esc === 114 || esc === 116) {
            i++;
            continue;
          }
          if (esc === 117) { // 'u'
            if (i + 4 >= end) return 1;
            if (!jsonlIsHex(jsonlCodeAt(src, isBytes, i + 1)) ||
                !jsonlIsHex(jsonlCodeAt(src, isBytes, i + 2)) ||
                !jsonlIsHex(jsonlCodeAt(src, isBytes, i + 3)) ||
                !jsonlIsHex(jsonlCodeAt(src, isBytes, i + 4))) {
              return 2;
            }
            i += 5;
            continue;
          }
          return 2;
        }
        i++;
      }
      return 1; // incomplete
    };

    const scanKeyword = (kw) => {
      const klen = kw.length;
      for (let k = 0; k < klen; k++) {
        if (i + k >= end) return 1; // incomplete prefix
        if (jsonlCodeAt(src, isBytes, i + k) !== kw.charCodeAt(k)) return 2;
      }
      i += klen;
      return 0;
    };

    const scanNumber = (inContainer) => {
      if (jsonlCodeAt(src, isBytes, i) === 45) { // '-'
        i++;
        if (i >= end) return 1;
      }
      const d0 = jsonlCodeAt(src, isBytes, i);
      if (d0 === 48) { // '0'
        i++;
      } else if (d0 >= 49 && d0 <= 57) { // '1'..'9'
        i++;
        while (i < end) {
          const d = jsonlCodeAt(src, isBytes, i);
          if (d >= 48 && d <= 57) i++;
          else break;
        }
      } else {
        return 2;
      }
      if (i < end && jsonlCodeAt(src, isBytes, i) === 46) { // '.'
        i++;
        if (i >= end) return 1;
        const fd = jsonlCodeAt(src, isBytes, i);
        if (fd < 48 || fd > 57) return 2;
        i++;
        while (i < end) {
          const d = jsonlCodeAt(src, isBytes, i);
          if (d >= 48 && d <= 57) i++;
          else break;
        }
      }
      if (i < end) {
        const ec = jsonlCodeAt(src, isBytes, i);
        if (ec === 101 || ec === 69) { // 'e' or 'E'
          const preExp = i;
          i++;
          if (i < end && (jsonlCodeAt(src, isBytes, i) === 43 || jsonlCodeAt(src, isBytes, i) === 45)) {
            i++;
          }
          if (i >= end) {
            if (inContainer) return 1;
            i = preExp;
            return 0;
          }
          const ed = jsonlCodeAt(src, isBytes, i);
          if (ed < 48 || ed > 57) {
            if (inContainer) return 2;
            i = preExp;
            return 0;
          }
          i++;
          while (i < end) {
            const d = jsonlCodeAt(src, isBytes, i);
            if (d >= 48 && d <= 57) i++;
            else break;
          }
        }
      }
      return 0;
    };

    let mode = 0; // 0 = expecting value
    while (true) {
      while (i < end && jsonlIsWs(jsonlCodeAt(src, isBytes, i))) i++;
      if (i >= end) return { status: 'incomplete', end: i };

      if (mode === 0) {
        const c = jsonlCodeAt(src, isBytes, i);
        if (c === 123) { // '{'
          if (stack.length >= MAX_JSONL_DEPTH) return { status: 'error', end: i };
          stack.push(1);
          i++;
          mode = 1;
          continue;
        }
        if (c === 91) { // '['
          if (stack.length >= MAX_JSONL_DEPTH) return { status: 'error', end: i };
          stack.push(5);
          i++;
          mode = 5;
          continue;
        }
        let rc;
        if (c === 34) rc = scanString();
        else if (c === 116) rc = scanKeyword('true');
        else if (c === 102) rc = scanKeyword('false');
        else if (c === 110) rc = scanKeyword('null');
        else if (c === 45 || (c >= 48 && c <= 57)) rc = scanNumber(stack.length > 0);
        else return { status: 'error', end: i };

        if (rc === 1) return { status: 'incomplete', end: i };
        if (rc === 2) return { status: 'error', end: i };

        if (stack.length === 0) return { status: 'ok', end: i };
        const top = stack[stack.length - 1];
        mode = top === 3 ? 4 : 6;
        continue;
      }

      if (mode === 1) { // object expecting key or '}'
        const c = jsonlCodeAt(src, isBytes, i);
        if (c === 125) {
          i++;
          stack.pop();
          if (stack.length === 0) return { status: 'ok', end: i };
          mode = stack[stack.length - 1] === 3 ? 4 : 6;
          continue;
        }
        if (c !== 34) return { status: 'error', end: i };
        const rc = scanString();
        if (rc === 1) return { status: 'incomplete', end: i };
        if (rc === 2) return { status: 'error', end: i };
        stack[stack.length - 1] = 2;
        mode = 2;
        continue;
      }

      if (mode === 2) { // object expecting ':'
        if (jsonlCodeAt(src, isBytes, i) !== 58) return { status: 'error', end: i };
        i++;
        stack[stack.length - 1] = 3;
        mode = 0;
        continue;
      }

      if (mode === 4) { // object expecting ',' or '}'
        const c = jsonlCodeAt(src, isBytes, i);
        if (c === 125) {
          i++;
          stack.pop();
          if (stack.length === 0) return { status: 'ok', end: i };
          mode = stack[stack.length - 1] === 3 ? 4 : 6;
          continue;
        }
        if (c !== 44) return { status: 'error', end: i };
        i++;
        while (i < end && jsonlIsWs(jsonlCodeAt(src, isBytes, i))) i++;
        if (i >= end) return { status: 'incomplete', end: i };
        if (jsonlCodeAt(src, isBytes, i) !== 34) return { status: 'error', end: i };
        const rc = scanString();
        if (rc === 1) return { status: 'incomplete', end: i };
        if (rc === 2) return { status: 'error', end: i };
        stack[stack.length - 1] = 2;
        mode = 2;
        continue;
      }

      if (mode === 5) { // array expecting value or ']'
        const c = jsonlCodeAt(src, isBytes, i);
        if (c === 93) {
          i++;
          stack.pop();
          if (stack.length === 0) return { status: 'ok', end: i };
          mode = stack[stack.length - 1] === 3 ? 4 : 6;
          continue;
        }
        stack[stack.length - 1] = 6;
        mode = 0;
        continue;
      }

      if (mode === 6) { // array expecting ',' or ']'
        const c = jsonlCodeAt(src, isBytes, i);
        if (c === 93) {
          i++;
          stack.pop();
          if (stack.length === 0) return { status: 'ok', end: i };
          mode = stack[stack.length - 1] === 3 ? 4 : 6;
          continue;
        }
        if (c !== 44) return { status: 'error', end: i };
        i++;
        mode = 0;
        continue;
      }
    }
  }

  function jsonlParseInternal(input, startArg, endArg) {
    if (input === undefined || input === null) {
      throw new TypeError('Bun.JSONL expects a string or Uint8Array');
    }
    let src;
    let isBytes = false;
    if (input instanceof Uint8Array) {
      if (input.buffer && input.buffer.detached) throw new TypeError('ArrayBuffer is detached');
      src = input;
      isBytes = true;
    } else if (ArrayBuffer.isView(input)) {
      if (input.buffer && input.buffer.detached) throw new TypeError('ArrayBuffer is detached');
      src = new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
      isBytes = true;
    } else if (input instanceof ArrayBuffer) {
      if (input.detached) throw new TypeError('ArrayBuffer is detached');
      src = new Uint8Array(input);
      isBytes = true;
    } else {
      src = String(input);
    }

    const totalLen = isBytes ? src.byteLength : src.length;
    let e = totalLen;
    if (endArg !== undefined) {
      const en = Number(endArg);
      if (!Number.isNaN(en) && en >= 0) {
        e = Number.isFinite(en) ? Math.min(totalLen, Math.floor(en)) : totalLen;
      }
    }
    let s = 0;
    if (startArg !== undefined) {
      const sn = Number(startArg);
      if (!Number.isNaN(sn) && sn >= 0) {
        s = Number.isFinite(sn) ? Math.min(e, Math.floor(sn)) : e;
      }
    }

    if (s >= e) {
      return { values: [], read: s, done: true, error: null };
    }

    let pos = s;
    let lastRead = s;

    // Strip UTF-8 BOM at offset 0 for byte inputs only
    if (isBytes && pos === 0 && e >= 3 && src[0] === 0xef && src[1] === 0xbb && src[2] === 0xbf) {
      pos = 3;
      lastRead = 3;
    }

    const values = [];
    const FAST_LINE_LIMIT = 4 * 1024 * 1024;
    while (pos < e) {
      // Fast single-line path using native indexOf('\n') + JSON.parse for typical JSONL lines
      // (avoids per-char JS loops on 1 MB strings, 100k-line inputs, and huge whitespace).
      // Skip fast path on huge byte buffers (> 4 MB) so 4 GB inputs fail at byte 0 in O(1).
      if (!isBytes || (e - pos) <= FAST_LINE_LIMIT) {
        let nl = isBytes ? src.indexOf(10, pos) : src.indexOf('\n', pos);
        if (nl === -1 || nl > e) nl = e;
        let lineStart = pos;
        let lineEnd = nl;
        // Skip huge whitespace-only string lines in native code via .trim()
        if (!isBytes && lineEnd - lineStart > 512 && src.slice(lineStart, lineEnd).trim().length === 0) {
          pos = nl < e ? nl + 1 : e;
          continue;
        }
        // Trim leading horizontal/CR whitespace and trailing horizontal/CR whitespace
        while (lineEnd > lineStart) {
          const tc = isBytes ? src[lineEnd - 1] : src.charCodeAt(lineEnd - 1);
          if (tc === 32 || tc === 9 || tc === 13) lineEnd--;
          else break;
        }
        if (lineEnd === lineStart) {
          // Empty or whitespace-only line
          pos = nl < e ? nl + 1 : e;
          continue;
        }
        // Only take fast path when lineStart does not begin with invalid whitespace
        let hasValidFast = true;
        if (isBytes) {
          // Ensure slice has no invalid UTF-8 bytes before passing to JSON.parse? Buffer handles UTF-8,
          // so only use fast path if first non-ws byte is a valid JSON value starter.
          while (lineStart < lineEnd) {
            const lc = src[lineStart];
            if (lc === 32 || lc === 9 || lc === 13) lineStart++;
            else break;
          }
          if (lineStart === lineEnd) { pos = nl < e ? nl + 1 : e; continue; }
          const fc = src[lineStart];
          if (fc !== 123 && fc !== 91 && fc !== 34 && fc !== 116 && fc !== 102 && fc !== 110 && fc !== 45 && (fc < 48 || fc > 57)) {
            hasValidFast = false;
          }
        } else {
          while (lineStart < lineEnd) {
            const lc = src.charCodeAt(lineStart);
            if (lc === 32 || lc === 9 || lc === 13) lineStart++;
            else break;
          }
          if (lineStart === lineEnd) { pos = nl < e ? nl + 1 : e; continue; }
          const fc = src.charCodeAt(lineStart);
          if (fc !== 123 && fc !== 91 && fc !== 34 && fc !== 116 && fc !== 102 && fc !== 110 && fc !== 45 && (fc < 48 || fc > 57)) {
            hasValidFast = false;
          }
        }
        if (hasValidFast) {
          try {
            const slice = isBytes
              ? Buffer.from(src.buffer, src.byteOffset + lineStart, lineEnd - lineStart).toString('utf8')
              : src.slice(lineStart, lineEnd);
            const parsedFast = JSON.parse(slice);
            values.push(parsedFast);
            lastRead = lineEnd;
            pos = nl < e ? nl + 1 : e;
            continue;
          } catch {
            // Fall through to full iterative scanner (multi-line JSON, incomplete chunk, or error)
          }
        }
      }

      while (pos < e && jsonlIsWs(jsonlCodeAt(src, isBytes, pos))) pos++;
      if (pos >= e) {
        return { values, read: lastRead, done: true, error: null };
      }
      const valStart = pos;
      const scanned = jsonlScanValue(src, isBytes, valStart, e);
      if (scanned.status === 'incomplete') {
        return { values, read: lastRead, done: false, error: null };
      }
      if (scanned.status === 'error') {
        return { values, read: lastRead, done: false, error: new SyntaxError('Failed to parse JSONL') };
      }
      const valEnd = scanned.end;
      let parsed;
      try {
        const slice = isBytes
          ? Buffer.from(src.buffer, src.byteOffset + valStart, valEnd - valStart).toString('utf8')
          : src.slice(valStart, valEnd);
        parsed = JSON.parse(slice);
      } catch (err) {
        const syn = err instanceof SyntaxError ? err : new SyntaxError(String(err && err.message ? err.message : 'Failed to parse JSONL'));
        return { values, read: lastRead, done: false, error: syn };
      }
      values.push(parsed);
      lastRead = valEnd;
      pos = valEnd;

      // Skip horizontal whitespace (space / tab) after value; require EOF or newline (\n / \r)
      while (pos < e) {
        const c = jsonlCodeAt(src, isBytes, pos);
        if (c === 32 || c === 9) pos++;
        else break;
      }
      if (pos >= e) {
        return { values, read: lastRead, done: true, error: null };
      }
      const sep = jsonlCodeAt(src, isBytes, pos);
      if (sep !== 10 && sep !== 13) {
        return { values, read: lastRead, done: false, error: new SyntaxError('Failed to parse JSONL') };
      }
      pos++;
    }
    return { values, read: lastRead, done: true, error: null };
  }

  bunApi.JSONL = {
    [Symbol.toStringTag]: 'JSONL',
    parse(input) {
      const res = jsonlParseInternal(input, undefined, undefined);
      if (res.error !== null && res.values.length === 0) {
        throw res.error;
      }
      return res.values;
    },
    parseChunk(input, start, end) {
      return jsonlParseInternal(input, start, end);
    },
  };

  // Bun.JSON5
  bunApi.JSON5 = {
    parse(input) {
      const text = typeof input === 'string' ? input : Buffer.from(input).toString('utf8');
      // Strip single-line and multi-line comments outside strings, quote unquoted keys, strip trailing commas
      let out = '';
      let i = 0;
      const len = text.length;
      while (i < len) {
        const ch = text[i];
        if (ch === '"' || ch === "'") {
          const quote = ch;
          out += '"';
          i++;
          while (i < len && text[i] !== quote) {
            if (text[i] === '\\' && i + 1 < len) {
              const nxt = text[i + 1];
              if (nxt === '\n') { i += 2; continue; }
              if (nxt === '\r' && text[i + 2] === '\n') { i += 3; continue; }
              if (nxt === "'") { out += "'"; i += 2; continue; }
              out += text[i] + nxt;
              i += 2;
            } else if (text[i] === '"' && quote === "'") {
              out += '\\"';
              i++;
            } else {
              out += text[i++];
            }
          }
          out += '"';
          i++;
        } else if (ch === '/' && text[i + 1] === '/') {
          while (i < len && text[i] !== '\n') i++;
        } else if (ch === '/' && text[i + 1] === '*') {
          i += 2;
          while (i + 1 < len && !(text[i] === '*' && text[i + 1] === '/')) i++;
          i += 2;
        } else {
          out += text[i++];
        }
      }
      // Quote bare identifier keys and strip trailing commas
      out = out.replace(/([{,]\s*)([A-Za-z_$][A-Za-z0-9_$]*)(\s*:)/g, '$1"$2"$3');
      out = out.replace(/,\s*([}\]])/g, '$1');
      return JSON.parse(out);
    },
  };

  // Bun.TOML (practical TOML parser: tables, nested tables, arrays, strings, numbers, bools, inline tables)
  bunApi.TOML = {
    parse(input) {
      const text = typeof input === 'string' ? input : Buffer.from(input).toString('utf8');
      const root = {};
      let target = root;
      function parseVal(raw) {
        const s = raw.trim();
        if (s === 'true') return true;
        if (s === 'false') return false;
        if ((s.startsWith('"') && s.endsWith('"')) || (s.startsWith("'") && s.endsWith("'"))) {
          return s.startsWith('"') ? JSON.parse(s) : s.slice(1, -1);
        }
        if (s.startsWith('[') && s.endsWith(']')) {
          const inner = s.slice(1, -1).trim();
          if (!inner) return [];
          const items = [];
          let cur = '', depth = 0, inQ = null;
          for (let i = 0; i < inner.length; i++) {
            const c = inner[i];
            if (inQ) {
              cur += c;
              if (c === '\\' && inQ === '"') { cur += inner[++i] || ''; }
              else if (c === inQ) inQ = null;
            } else if (c === '"' || c === "'") { inQ = c; cur += c; }
            else if (c === '[' || c === '{') { depth++; cur += c; }
            else if (c === ']' || c === '}') { depth--; cur += c; }
            else if (c === ',' && depth === 0) { if (cur.trim()) items.push(parseVal(cur)); cur = ''; }
            else cur += c;
          }
          if (cur.trim()) items.push(parseVal(cur));
          return items;
        }
        if (s.startsWith('{') && s.endsWith('}')) {
          const obj = {};
          const inner = s.slice(1, -1).trim();
          if (!inner) return obj;
          for (const part of inner.split(',')) {
            const eq = part.indexOf('=');
            if (eq !== -1) obj[part.slice(0, eq).trim().replace(/^["']|["']$/g, '')] = parseVal(part.slice(eq + 1));
          }
          return obj;
        }
        const cleaned = s.replace(/_/g, '');
        if (/^[+-]?\d+$/.test(cleaned)) return Number(cleaned);
        if (/^[+-]?\d+\.\d+(?:[eE][+-]?\d+)?$/.test(cleaned)) return Number(cleaned);
        return s;
      }
      for (const rawLine of text.split(/\r?\n/)) {
        let line = '';
        let inQ = null;
        for (let i = 0; i < rawLine.length; i++) {
          const c = rawLine[i];
          if (inQ) {
            line += c;
            if (c === '\\' && inQ === '"') line += rawLine[++i] || '';
            else if (c === inQ) inQ = null;
          } else if (c === '"' || c === "'") { inQ = c; line += c; }
          else if (c === '#') break;
          else line += c;
        }
        line = line.trim();
        if (!line) continue;
        if (line.startsWith('[[') && line.endsWith(']]')) {
          const path = line.slice(2, -2).trim().split('.').map(p => p.trim().replace(/^["']|["']$/g, ''));
          let cur = root;
          for (let i = 0; i < path.length - 1; i++) {
            if (!cur[path[i]]) cur[path[i]] = {};
            cur = cur[path[i]];
          }
          const last = path[path.length - 1];
          if (!Array.isArray(cur[last])) cur[last] = [];
          const entry = {};
          cur[last].push(entry);
          target = entry;
          continue;
        }
        if (line.startsWith('[') && line.endsWith(']')) {
          const path = line.slice(1, -1).trim().split('.').map(p => p.trim().replace(/^["']|["']$/g, ''));
          let cur = root;
          for (const seg of path) {
            if (!cur[seg]) cur[seg] = {};
            cur = cur[seg];
          }
          target = cur;
          continue;
        }
        const eq = line.indexOf('=');
        if (eq !== -1) {
          const key = line.slice(0, eq).trim().replace(/^["']|["']$/g, '');
          target[key] = parseVal(line.slice(eq + 1));
        }
      }
      return root;
    },
  };

  // Bun.spawnSync backed by native child_process.spawnSync
  bunApi.spawnSync = function spawnSync(cmd, opts) {
    let argv, options;
    if (Array.isArray(cmd)) { argv = cmd; options = opts || {}; }
    else if (cmd && typeof cmd === 'object' && Array.isArray(cmd.cmd)) { argv = cmd.cmd; options = cmd; }
    else throw new TypeError('Bun.spawnSync expects a command array or options object with cmd');
    for (let i = 0; i < argv.length; i++) {
      if (String(argv[i]).includes('\0')) {
        const e = new TypeError(`The argument 'args[${i}]' must be a string without null bytes.`);
        e.code = 'ERR_INVALID_ARG_VALUE';
        throw e;
      }
    }
    if (options && options.cwd !== undefined && options.cwd !== null && String(options.cwd).includes('\0')) {
      const e = new TypeError("The argument 'cwd' must be a string without null bytes.");
      e.code = 'ERR_INVALID_ARG_VALUE';
      throw e;
    }
    if (options && options.env && typeof options.env === 'object') {
      for (const [ek, ev] of Object.entries(options.env)) {
        if (String(ek).includes('\0') || (ev !== undefined && ev !== null && String(ev).includes('\0'))) {
          const e = new TypeError("The argument 'env' must be a string without null bytes.");
          e.code = 'ERR_INVALID_ARG_VALUE';
          throw e;
        }
      }
    }
    const res = childProcess.spawnSync(argv[0], argv.slice(1), {
      cwd: options.cwd,
      env: options.env,
      input: options.stdin && ArrayBuffer.isView(options.stdin) ? options.stdin : undefined,
    });
    return {
      exitCode: res.status === null ? 1 : res.status,
      signalCode: res.signal,
      stdout: res.stdout || Buffer.alloc(0),
      stderr: res.stderr || Buffer.alloc(0),
      success: res.status === 0 && res.signal === null,
      pid: res.pid || 0,
    };
  };

  bunApi.allocUnsafe = function allocUnsafe(size) {
    return Buffer.allocUnsafe(size);
  };
  bunApi.concatArrayBuffers = function concatArrayBuffers(chunks) {
    let total = 0;
    const views = [];
    for (const c of chunks) {
      const v = c instanceof ArrayBuffer ? new Uint8Array(c) : new Uint8Array(c.buffer, c.byteOffset, c.byteLength);
      views.push(v);
      total += v.byteLength;
    }
    const out = new Uint8Array(total);
    let offset = 0;
    for (const v of views) { out.set(v, offset); offset += v.byteLength; }
    return out.buffer;
  };

  async function collectStream(stream) {
    const chunks = [];
    if (stream && typeof stream.getReader === 'function') {
      const reader = stream.getReader();
      try {
        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          if (value !== undefined) chunks.push(value);
        }
      } finally {
        try { reader.releaseLock(); } catch {}
      }
    } else if (stream && Symbol.asyncIterator in stream) {
      for await (const chunk of stream) chunks.push(chunk);
    }
    return chunks;
  }
  bunApi.readableStreamToArray = collectStream;
  function _tryConsumeSyncStreamBytes(stream) {
    if (stream && typeof stream._homeConsumeSyncBytes === 'function') {
      return stream._homeConsumeSyncBytes();
    }
    return null;
  }
  function _decodeUtf8NoBom(bytes) {
    const view = bytes.byteLength >= 3 && bytes[0] === 0xef && bytes[1] === 0xbb && bytes[2] === 0xbf
      ? bytes.subarray(3)
      : bytes;
    return Buffer.from(view.buffer, view.byteOffset, view.byteLength).toString('utf8');
  }
  bunApi.readableStreamToBytes = function readableStreamToBytes(stream) {
    const syncBytes = _tryConsumeSyncStreamBytes(stream);
    if (syncBytes !== null) return Promise.resolve(syncBytes);
    return collectStream(stream).then((chunks) => new Uint8Array(bunApi.concatArrayBuffers(chunks.map(c => typeof c === 'string' ? Buffer.from(c) : c))));
  };
  bunApi.readableStreamToArrayBuffer = function readableStreamToArrayBuffer(stream) {
    const syncBytes = _tryConsumeSyncStreamBytes(stream);
    if (syncBytes !== null) return Promise.resolve(syncBytes.buffer.slice(syncBytes.byteOffset, syncBytes.byteOffset + syncBytes.byteLength));
    return bunApi.readableStreamToBytes(stream).then((bytes) => bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength));
  };
  bunApi.readableStreamToText = function readableStreamToText(stream) {
    const syncBytes = _tryConsumeSyncStreamBytes(stream);
    if (syncBytes !== null) return Promise.resolve(_decodeUtf8NoBom(syncBytes));
    return bunApi.readableStreamToBytes(stream).then(_decodeUtf8NoBom);
  };
  bunApi.readableStreamToJSON = function readableStreamToJSON(stream) {
    const syncBytes = _tryConsumeSyncStreamBytes(stream);
    if (syncBytes !== null) {
      try { return Promise.resolve(JSON.parse(_decodeUtf8NoBom(syncBytes))); }
      catch (err) { return Promise.reject(err); }
    }
    return bunApi.readableStreamToText(stream).then((t) => JSON.parse(t));
  };

  // ---- Bun.stripANSI ----
  bunApi.stripANSI = function stripANSI(str) {
    const s = String(str);
    let out = '';
    let last = 0;
    const len = s.length;
    for (let i = 0; i < len;) {
      const ansi = scanAnsiSequence(s, i);
      if (ansi) {
        if (i > last) out += s.slice(last, i);
        i = ansi.end;
        last = i;
      } else {
        i++;
      }
    }
    return last === 0 ? s : out + s.slice(last);
  };

  // ---- Bun.randomUUIDv7 ----
  let uuid7LastMs = -1;
  let uuid7Seq = 0;
  bunApi.randomUUIDv7 = function randomUUIDv7(encoding, timestamp) {
    if (typeof encoding === 'number' || encoding instanceof Date) {
      timestamp = encoding;
      encoding = 'hex';
    }
    const enc = encoding === undefined ? 'hex' : encoding;
    let ms;
    if (timestamp === undefined) {
      ms = Date.now();
    } else if (timestamp instanceof Date) {
      ms = timestamp.getTime();
    } else {
      ms = Number(timestamp);
    }
    const msInt = Math.max(0, Math.floor(ms));
    const bytes = cryptoApi.randomBytes(16);
    if (msInt === uuid7LastMs) {
      uuid7Seq = (uuid7Seq + 1) & 0x0fff;
    } else {
      uuid7LastMs = msInt;
      uuid7Seq = ((bytes[6] & 0x0f) << 8) | bytes[7];
    }
    const msBig = BigInt(msInt);
    bytes[0] = Number((msBig >> 40n) & 0xffn);
    bytes[1] = Number((msBig >> 32n) & 0xffn);
    bytes[2] = Number((msBig >> 24n) & 0xffn);
    bytes[3] = Number((msBig >> 16n) & 0xffn);
    bytes[4] = Number((msBig >> 8n) & 0xffn);
    bytes[5] = Number(msBig & 0xffn);
    bytes[6] = 0x70 | ((uuid7Seq >> 8) & 0x0f);
    bytes[7] = uuid7Seq & 0xff;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    if (enc === 'buffer') return Buffer.from(bytes);
    if (enc === 'base64') return Buffer.from(bytes).toString('base64');
    if (enc === 'base64url') return Buffer.from(bytes).toString('base64url');
    const hex = Buffer.from(bytes).toString('hex');
    return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
  };

  // ---- Bun.Cookie & Bun.CookieMap (RFC 6265) ----
  const COOKIE_NAME_RE = /^[\x21-\x3a\x3c\x3e-\x7e]+$/;
  const COOKIE_DOMAIN_RE = /^[\x21-\x3a\x3c-\x7e]+$/;
  const COOKIE_DOMAIN_BAD_RE = /[\s;\/\\*!()]/;
  const COOKIE_PATH_RE = /^[\x20-\x3a\x3c-\x7e]*$/;
  function toCookieUSVString(str) {
    const s = String(str);
    let out = '';
    let last = 0;
    const len = s.length;
    for (let i = 0; i < len; i++) {
      const c = s.charCodeAt(i);
      if (c >= 0xd800 && c <= 0xdbff) {
        if (i + 1 < len) {
          const n = s.charCodeAt(i + 1);
          if (n >= 0xdc00 && n <= 0xdfff) { i++; continue; }
        }
        out += s.slice(last, i) + '\ufffd';
        last = i + 1;
      } else if (c >= 0xdc00 && c <= 0xdfff) {
        out += s.slice(last, i) + '\ufffd';
        last = i + 1;
      }
    }
    return last === 0 ? s : out + s.slice(last);
  }
  function validateCookieName(name) {
    if (!name) throw new TypeError('name is required');
    if (!COOKIE_NAME_RE.test(name)) throw new TypeError('Invalid cookie name: contains invalid characters');
  }
  function validateCookieDomain(domain) {
    if (domain === null || domain === undefined || domain === '') return null;
    const d = String(domain);
    if (!COOKIE_DOMAIN_RE.test(d) || COOKIE_DOMAIN_BAD_RE.test(d)) {
      throw new TypeError('Invalid cookie domain: contains invalid characters');
    }
    return d;
  }
  function validateCookiePath(path) {
    if (path === null || path === undefined) return '/';
    const p = String(path);
    if (!COOKIE_PATH_RE.test(p)) {
      throw new TypeError('Invalid cookie path: contains invalid characters');
    }
    return p;
  }
  function decodeCookieValue(raw) {
    if (raw.indexOf('%') === -1) return raw;
    try {
      return decodeURIComponent(raw);
    } catch {
      // Decode valid %XX byte runs via UTF-8 replacement, leaving invalid % literals intact
      const bytes = [];
      let hasPct = false;
      for (let i = 0; i < raw.length; i++) {
        if (raw[i] === '%' && i + 2 < raw.length) {
          const h1 = raw.charCodeAt(i + 1);
          const h2 = raw.charCodeAt(i + 2);
          const hex = (c) => (c >= 48 && c <= 57) ? c - 48 : (c >= 65 && c <= 70) ? c - 55 : (c >= 97 && c <= 102) ? c - 87 : -1;
          const v1 = hex(h1);
          const v2 = hex(h2);
          if (v1 >= 0 && v2 >= 0) {
            bytes.push((v1 << 4) | v2);
            i += 2;
            hasPct = true;
            continue;
          }
        }
        const cp = raw.codePointAt(i);
        if (cp > 0xffff) i++;
        const enc = Buffer.from(String.fromCodePoint(cp), 'utf8');
        for (let b = 0; b < enc.length; b++) bytes.push(enc[b]);
      }
      return hasPct ? Buffer.from(bytes).toString('utf8') : raw;
    }
  }
  class Cookie {
    constructor(nameOrOpts, value, options) {
      if (arguments.length === 1 && typeof nameOrOpts === 'string' && nameOrOpts.includes('=')) {
        return Cookie.parse(nameOrOpts);
      }
      let opts;
      if (nameOrOpts && typeof nameOrOpts === 'object' && !(nameOrOpts instanceof Cookie)) {
        opts = nameOrOpts;
      } else if (nameOrOpts instanceof Cookie) {
        opts = {
          name: nameOrOpts.name, value: nameOrOpts.value, domain: nameOrOpts.domain,
          path: nameOrOpts.path, expires: nameOrOpts.expires, maxAge: nameOrOpts.maxAge,
          secure: nameOrOpts.secure, httpOnly: nameOrOpts.httpOnly, sameSite: nameOrOpts.sameSite,
          partitioned: nameOrOpts.partitioned,
        };
      } else {
        opts = { ...(options || {}), name: nameOrOpts, value: value === undefined ? '' : value };
      }
      const name = String(opts.name ?? '');
      validateCookieName(name);
      this._name = name;
      this._value = toCookieUSVString(opts.value ?? '');
      this._domain = validateCookieDomain(opts.domain);
      this._path = validateCookiePath(opts.path);
      if (opts.expires !== undefined && opts.expires !== null) {
        const exp = opts.expires;
        if (exp instanceof Date) {
          if (Number.isNaN(exp.getTime())) throw new TypeError('expires must be a valid Date (or Number)');
          this.expires = new Date(exp.getTime());
        } else if (typeof exp === 'number') {
          if (!Number.isFinite(exp)) throw new TypeError('expires must be a valid Number');
          this.expires = new Date(exp * 1000);
        } else if (typeof exp === 'string') {
          const d = new Date(exp);
          if (Number.isNaN(d.getTime())) throw new TypeError('Invalid cookie expiration date');
          this.expires = d;
        } else {
          const repr = Array.isArray(exp)
            ? `[ ${exp.join(', ')} ]`
            : (typeof exp === 'boolean' ? String(exp) : String(exp));
          throw new TypeError(`The argument 'expires' Invalid expires value. Must be a Date or a number. Received ${repr}`);
        }
      } else {
        this.expires = undefined;
      }
      this.maxAge = opts.maxAge != null ? Number(opts.maxAge) : undefined;
      this.secure = Boolean(opts.secure);
      this.httpOnly = Boolean(opts.httpOnly);
      this.partitioned = Boolean(opts.partitioned);
      const ss = opts.sameSite != null ? String(opts.sameSite).toLowerCase() : 'lax';
      if (ss !== 'strict' && ss !== 'lax' && ss !== 'none') throw new TypeError("Invalid sameSite value. Must be 'strict', 'lax', or 'none'");
      this.sameSite = ss;
    }
    get name() { return this._name; }
    set name(_v) { /* read-only after construction, matches Bun.Cookie */ }
    get value() { return this._value; }
    set value(v) { this._value = toCookieUSVString(v ?? ''); }
    get domain() { return this._domain; }
    set domain(v) { this._domain = validateCookieDomain(v); }
    get path() { return this._path; }
    set path(v) { this._path = validateCookiePath(v); }
    isExpired() {
      if (this.maxAge !== undefined && this.maxAge <= 0) return true;
      if (this.expires !== undefined && this.expires.getTime() <= Date.now()) return true;
      return false;
    }
    serialize() {
      let s = `${this._name}=${encodeURIComponent(this._value)}`;
      if (this._domain) s += `; Domain=${this._domain}`;
      if (this._path) s += `; Path=${this._path}`;
      if (this.expires) s += `; Expires=${this.expires.toUTCString()}`;
      if (this.maxAge !== undefined && Number.isFinite(this.maxAge)) s += `; Max-Age=${Math.floor(this.maxAge)}`;
      if (this.secure) s += '; Secure';
      if (this.httpOnly) s += '; HttpOnly';
      if (this.partitioned) s += '; Partitioned';
      if (this.sameSite) s += `; SameSite=${this.sameSite[0].toUpperCase()}${this.sameSite.slice(1)}`;
      return s;
    }
    toString() { return this.serialize(); }
    toJSON() {
      const out = { name: this._name, value: this._value, path: this._path, secure: this.secure, httpOnly: this.httpOnly, sameSite: this.sameSite, partitioned: this.partitioned };
      if (this._domain !== null) out.domain = this._domain;
      if (this.expires !== undefined) out.expires = this.expires;
      if (this.maxAge !== undefined) out.maxAge = this.maxAge;
      return out;
    }
    static parse(cookieStr) {
      const rawStr = String(cookieStr || '');
      if (/[\x00\r\n\u2028\u2029]|[^\x00-\x7f]/.test(rawStr)) {
        throw new TypeError('Invalid cookie string: invalid characters are not allowed');
      }
      const str = rawStr.trim();
      const parts = str.split(';').map(p => p.trim()).filter(Boolean);
      if (parts.length === 0) throw new TypeError('Empty cookie string');
      const eq = parts[0].indexOf('=');
      if (eq <= 0) throw new TypeError('Invalid cookie string');
      const opts = { name: parts[0].slice(0, eq).trim(), value: decodeCookieValue(parts[0].slice(eq + 1).trim()) };
      for (let i = 1; i < parts.length; i++) {
        const aEq = parts[i].indexOf('=');
        const k = (aEq >= 0 ? parts[i].slice(0, aEq) : parts[i]).trim().toLowerCase();
        const v = aEq >= 0 ? parts[i].slice(aEq + 1).trim() : '';
        if (k === 'domain') opts.domain = v;
        else if (k === 'path') opts.path = v;
        else if (k === 'expires') opts.expires = new Date(v);
        else if (k === 'max-age') opts.maxAge = Number(v);
        else if (k === 'secure') opts.secure = true;
        else if (k === 'httponly') opts.httpOnly = true;
        else if (k === 'partitioned') opts.partitioned = true;
        else if (k === 'samesite') opts.sameSite = v.toLowerCase();
      }
      return new Cookie(opts);
    }
    static from(name, value, options) { return new Cookie(name, value, options); }
  }

  class CookieMap {
    constructor(init) {
      this._map = new Map();
      this._changes = new Map();
      if (typeof init === 'string') {
        for (const pair of init.split(';')) {
          const t = pair.trim();
          if (!t) continue;
          const eq = t.indexOf('=');
          if (eq > 0) {
            const ck = t.slice(0, eq).trim();
            if (!this._map.has(ck)) this._map.set(ck, decodeCookieValue(t.slice(eq + 1).trim()));
          }
        }
      } else if (Array.isArray(init)) {
        for (let i = 0; i < init.length; i++) {
          const pair = init[i];
          if (!Array.isArray(pair) || pair.length !== 2) {
            throw new TypeError('Expected arrays of exactly two strings');
          }
          this._map.set(String(pair[0]), String(pair[1]));
        }
      } else if (init && typeof init === 'object') {
        for (const [k, v] of Object.entries(init)) this._map.set(k, String(v));
      }
    }
    get size() { return this._map.size; }
    get(name) { return this._map.get(String(name)) ?? null; }
    has(name) { return this._map.has(String(name)); }
    set(nameOrCookie, value, options) {
      if (nameOrCookie instanceof Cookie) {
        this._map.set(nameOrCookie.name, nameOrCookie.value);
        this._changes.set(nameOrCookie.name, nameOrCookie);
      } else if (nameOrCookie && typeof nameOrCookie === 'object') {
        const c = new Cookie(nameOrCookie);
        this._map.set(c.name, c.value);
        this._changes.set(c.name, c);
      } else {
        const c = new Cookie(String(nameOrCookie), String(value ?? ''), options);
        this._map.set(c.name, c.value);
        this._changes.set(c.name, c);
      }
    }
    delete(nameOrOpts, options) {
      const name = typeof nameOrOpts === 'object' && nameOrOpts ? String(nameOrOpts.name) : String(nameOrOpts);
      const opts = typeof nameOrOpts === 'object' && nameOrOpts ? nameOrOpts : (options || {});
      this._map.delete(name);
      this._changes.set(name, new Cookie({ ...opts, name, value: '', expires: new Date(0) }));
    }
    toJSON() {
      const out = {};
      for (const [k, v] of this._map.entries()) out[k] = v;
      return out;
    }
    toSetCookieHeaders() {
      const out = [];
      for (const c of this._changes.values()) out.push(c.serialize());
      return out;
    }
    entries() { return this._map.entries(); }
    keys() { return this._map.keys(); }
    values() { return this._map.values(); }
    forEach(fn, thisArg) { this._map.forEach((v, k) => fn.call(thisArg, v, k, this)); }
    [Symbol.iterator]() { return this._map.entries(); }
  }
  bunApi.Cookie = Cookie;
  bunApi.CookieMap = CookieMap;

  // ---- Bun.inspect.table ----
  bunApi.inspect.table = function table(tabularData, properties) {
    if (!Array.isArray(tabularData) || tabularData.length === 0) return '';
    const rows = tabularData.map((row, idx) => {
      if (row && typeof row === 'object') return { '(index)': idx, ...row };
      return { '(index)': idx, Values: row };
    });
    const cols = properties && Array.isArray(properties)
      ? ['(index)', ...properties]
      : Array.from(new Set(rows.flatMap(r => Object.keys(r))));
    const widths = cols.map(c => Math.max(c.length, ...rows.map(r => String(r[c] ?? '').length)));
    const sep = (l, m, r, f) => l + widths.map(w => f.repeat(w + 2)).join(m) + r;
    const fmtRow = vals => '│ ' + vals.map((v, i) => String(v).padEnd(widths[i])).join(' │ ') + ' │';
    const lines = [
      sep('┌', '┬', '┐', '─'),
      fmtRow(cols),
      sep('├', '┼', '┤', '─'),
      ...rows.map(r => fmtRow(cols.map(c => r[c] === undefined ? '' : String(r[c])))),
      sep('└', '┴', '┘', '─'),
    ];
    return lines.join('\n') + '\n';
  };

  // ---- Bun.ArrayBufferSink ----
  class ArrayBufferSink {
    constructor() {
      this._chunks = [];
      this._asUint8Array = false;
    }
    start(opts) {
      this._asUint8Array = Boolean(opts && opts.asUint8Array);
      this._chunks = [];
    }
    write(chunk) {
      if (typeof chunk === 'string') {
        const b = Buffer.from(chunk, 'utf8');
        this._chunks.push(new Uint8Array(b));
        return b.byteLength;
      }
      if (chunk instanceof ArrayBuffer) {
        this._chunks.push(new Uint8Array(chunk.slice(0)));
        return chunk.byteLength;
      }
      if (ArrayBuffer.isView(chunk)) {
        const u = new Uint8Array(chunk.buffer, chunk.byteOffset, chunk.byteLength);
        this._chunks.push(new Uint8Array(u));
        return u.byteLength;
      }
      throw new TypeError('ArrayBufferSink.write expects string, ArrayBuffer, or ArrayBufferView');
    }
    flush() {
      const ab = bunApi.concatArrayBuffers(this._chunks);
      this._chunks = [];
      return this._asUint8Array ? new Uint8Array(ab) : ab;
    }
    end() {
      return this.flush();
    }
  }
  bunApi.ArrayBufferSink = ArrayBufferSink;

  // ---- Bun.peek ----
  const isNativePromise = (v) => {
    if (!v || typeof v !== 'object') return false;
    const bMap = globalThis.__home_tool_builtins;
    const ut = bMap && (bMap['util/types'] || bMap['node:util/types']);
    if (ut && typeof ut.isPromise === 'function') return ut.isPromise(v);
    return v instanceof Promise;
  };
  function peek(val) {
    if (!isNativePromise(val)) return val;
    const st = globalThis.__home_promise_states && globalThis.__home_promise_states.get(val);
    if (st) return st.value;
    return val;
  }
  peek.status = function status(val) {
    if (!isNativePromise(val)) return 'fulfilled';
    const st = globalThis.__home_promise_states && globalThis.__home_promise_states.get(val);
    if (st) return st.status;
    return 'pending';
  };
  bunApi.peek = peek;

  // ---- Bun.$ shell template tag ----
  function shellEscape(str) {
    const s = String(str);
    if (s.length === 0) return "''";
    if (/^[a-zA-Z0-9_./:@%+=,-]+$/.test(s)) return s;
    return "'" + s.replace(/'/g, "'\\''") + "'";
  }
  class ShellError extends Error {
    constructor(res) {
      super(`Failed with exit code ${res.exitCode}`);
      this.name = 'ShellError';
      this.exitCode = res.exitCode;
      this.stdout = res.stdout;
      this.stderr = res.stderr;
    }
    text(enc) { return this.stdout.toString(enc || 'utf8'); }
    json() { return JSON.parse(this.text()); }
    bytes() { return new Uint8Array(this.stdout); }
  }
  function createShell(defaults) {
    const baseOpts = {
      cwd: defaults && defaults.cwd,
      env: defaults && defaults.env,
      throws: defaults && defaults.throws !== undefined ? defaults.throws : true,
      quiet: defaults && defaults.quiet !== undefined ? defaults.quiet : false,
    };
    function assertNoShellNull(val) {
      if (typeof val === 'string' && val.includes('\0')) {
        const e = new TypeError("The argument 'args' must be a string without null bytes.");
        e.code = 'ERR_INVALID_ARG_VALUE';
        throw e;
      }
    }
    function buildCmd(strings, values) {
      if (typeof strings === 'string') { assertNoShellNull(strings); return strings; }
      let out = '';
      for (let i = 0; i < strings.length; i++) {
        assertNoShellNull(strings[i]);
        out += strings[i];
        if (i < values.length) {
          const v = values[i];
          if (v && typeof v === 'object' && typeof v.raw === 'string') { assertNoShellNull(v.raw); out += v.raw; }
          else if (Buffer.isBuffer(v)) { const s = v.toString('utf8'); assertNoShellNull(s); out += shellEscape(s); }
          else if (v instanceof Uint8Array) { const s = Buffer.from(v).toString('utf8'); assertNoShellNull(s); out += shellEscape(s); }
          else if (v && typeof v === 'object' && Buffer.isBuffer(v.stdout) && typeof v.text === 'function') { const s = v.text(); assertNoShellNull(s); out += shellEscape(s); }
          else if (Array.isArray(v)) { for (let ai = 0; ai < v.length; ai++) assertNoShellNull(String(v[ai])); out += v.map(shellEscape).join(' '); }
          else if (v !== null && v !== undefined) { assertNoShellNull(String(v)); out += shellEscape(v); }
        }
      }
      return out;
    }
    function makeShellPromise(cmd) {
      const state = {
        cwd: baseOpts.cwd,
        env: baseOpts.env,
        throws: baseOpts.throws,
        quiet: baseOpts.quiet,
        ran: false,
        result: null,
      };
      function execOnce() {
        if (state.ran) return state.result;
        state.ran = true;
        const isWin = globalThis.process && globalThis.process.platform === 'win32';
        const shellExe = isWin ? ((globalThis.process.env && globalThis.process.env.COMSPEC) || 'cmd.exe') : '/bin/sh';
        const shellArgs = isWin ? ['/d', '/s', '/c', cmd] : ['-c', cmd];
        const r = childProcess.spawnSync(shellExe, shellArgs, {
          cwd: state.cwd,
          env: state.env,
          stdio: 'pipe',
        });
        const stdout = r.stdout ? (Buffer.isBuffer(r.stdout) ? r.stdout : Buffer.from(r.stdout)) : Buffer.alloc(0);
        const stderr = r.stderr ? (Buffer.isBuffer(r.stderr) ? r.stderr : Buffer.from(r.stderr)) : Buffer.alloc(0);
        const exitCode = r.status === null ? 1 : r.status;
        if (!state.quiet) {
          if (stdout.length > 0 && globalThis.process && globalThis.process.stdout) globalThis.process.stdout.write(stdout);
          if (stderr.length > 0 && globalThis.process && globalThis.process.stderr) globalThis.process.stderr.write(stderr);
        }
        const outObj = {
          exitCode,
          stdout,
          stderr,
          text(enc) { return stdout.toString(enc || 'utf8'); },
          json() { return JSON.parse(stdout.toString('utf8')); },
          bytes() { return new Uint8Array(stdout); },
          arrayBuffer() { return stdout.buffer.slice(stdout.byteOffset, stdout.byteOffset + stdout.byteLength); },
          blob() { return new Blob([stdout]); },
        };
        state.result = outObj;
        return outObj;
      }
      const sp = {
        cwd(dir) { state.cwd = dir; return sp; },
        env(e) { state.env = e; return sp; },
        quiet(q = true) { state.quiet = Boolean(q); return sp; },
        nothrow() { state.throws = false; return sp; },
        throws(t) { state.throws = Boolean(t); return sp; },
        then(onFulfilled, onRejected) {
          return Promise.resolve().then(() => {
            const out = execOnce();
            if (state.throws && out.exitCode !== 0) throw new ShellError(out);
            return out;
          }).then(onFulfilled, onRejected);
        },
        catch(onRejected) { return sp.then(undefined, onRejected); },
        finally(onFinally) { return sp.then(v => { onFinally(); return v; }, e => { onFinally(); throw e; }); },
        async text(enc) { state.quiet = true; const out = await sp; return out.text(enc); },
        async json() { state.quiet = true; const out = await sp; return out.json(); },
        async bytes() { state.quiet = true; const out = await sp; return out.bytes(); },
        async arrayBuffer() { state.quiet = true; const out = await sp; return out.arrayBuffer(); },
        async blob() { state.quiet = true; const out = await sp; return out.blob(); },
        async *lines() {
          state.quiet = true;
          const out = await sp;
          const raw = out.text();
          if (!raw) return;
          const parts = raw.split(/\r?\n/);
          if (parts.length > 0 && parts[parts.length - 1] === '') parts.pop();
          for (const line of parts) yield line;
        },
      };
      return sp;
    }
    function $(strings, ...values) {
      return makeShellPromise(buildCmd(strings, values));
    }
    $.cwd = function cwd(dir) { baseOpts.cwd = dir; return $; };
    $.env = function env(e) { baseOpts.env = e; return $; };
    $.quiet = function quiet(q = true) { baseOpts.quiet = Boolean(q); return $; };
    $.nothrow = function nothrow() { baseOpts.throws = false; return $; };
    $.throws = function throws(t) { baseOpts.throws = Boolean(t); return $; };
    $.escape = shellEscape;
    $.braces = function braces(pattern) { return [String(pattern)]; };
    $.ShellError = ShellError;
    return $;
  }
  bunApi.$ = createShell({});

  // Real POSIX PTY-backed Bun.Terminal (#503) + Bun.spawn({ terminal })
  const ptyOpen = globalThis.__home_tool_pty_open;
  const ptyResize = globalThis.__home_tool_pty_resize;
  const ptySetRawMode = globalThis.__home_tool_pty_set_raw_mode;
  const ptyRead = globalThis.__home_tool_pty_read;
  const ptyWrite = globalThis.__home_tool_pty_write;
  const ptyClose = globalThis.__home_tool_pty_close;
  const ptySpawn = globalThis.__home_tool_pty_spawn;
  const ptyWait = globalThis.__home_tool_pty_wait;
  const ptyKill = globalThis.__home_tool_pty_kill;

  class Terminal {
    constructor(options = {}) {
      if (options !== undefined && (typeof options !== 'object' || options === null)) {
        throw new TypeError('Bun.Terminal options must be an object');
      }
      if (typeof ptyOpen !== 'function') throw new Error('POSIX PTY host is unavailable on this platform');
      const cols = options.cols !== undefined ? Number(options.cols) : 80;
      const rows = options.rows !== undefined ? Number(options.rows) : 24;
      if (!Number.isInteger(cols) || cols < 1 || cols > 65535) throw new RangeError('Terminal cols must be an integer in [1, 65535]');
      if (!Number.isInteger(rows) || rows < 1 || rows > 65535) throw new RangeError('Terminal rows must be an integer in [1, 65535]');
      const opened = ptyOpen(cols, rows);
      if (!opened) throw new Error('openpty() failed');
      this._masterFd = opened.masterFd;
      this._slaveFd = opened.slaveFd;
      this._slaveName = opened.slaveName || '';
      this._cols = opened.cols;
      this._rows = opened.rows;
      this._closed = false;
      this._raw = false;
      this._onData = typeof options.data === 'function' ? options.data : null;
      this._onExit = typeof options.exit === 'function' ? options.exit : null;
      this._onDrain = typeof options.drain === 'function' ? options.drain : null;
      this._timer = null;
      this._persistent = true;
      this._startPolling();
    }
    _startPolling() {
      if (this._timer !== null || this._closed) return;
      this._timer = setInterval(() => {
        if (this._closed || this._masterFd < 0) { this._stopPolling(); return; }
        let reads = 0;
        while (reads++ < 16) {
          const hex = ptyRead(this._masterFd);
          if (hex === null) break;
          if (hex === false) {
            this.close();
            break;
          }
          if (typeof hex === 'string' && hex.length > 0 && this._onData) {
            const bytes = Buffer.from(hex, 'hex');
            this._onData(this, new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength));
          }
        }
      }, 10);
      if (!this._persistent && this._timer && typeof this._timer.unref === 'function') this._timer.unref();
    }
    _stopPolling() {
      if (this._timer !== null) {
        clearInterval(this._timer);
        this._timer = null;
      }
    }
    get closed() { return this._closed; }
    get cols() { return this._cols; }
    get rows() { return this._rows; }
    get name() { return this._slaveName; }
    write(chunk) {
      if (this._closed || this._masterFd < 0) return 0;
      const n = ptyWrite(this._masterFd, chunk);
      if (n > 0 && this._onDrain) this._onDrain(this);
      return n < 0 ? 0 : n;
    }
    resize(cols, rows) {
      if (this._closed || this._masterFd < 0) return;
      cols = Number(cols); rows = Number(rows);
      if (!Number.isInteger(cols) || cols < 1 || cols > 65535 || !Number.isInteger(rows) || rows < 1 || rows > 65535) {
        throw new RangeError('Terminal resize dimensions must be integers in [1, 65535]');
      }
      if (ptyResize(this._masterFd, cols, rows)) {
        this._cols = cols;
        this._rows = rows;
      }
    }
    setRawMode(flag) {
      if (this._closed || this._masterFd < 0) return;
      const targetFd = this._slaveFd >= 0 ? this._slaveFd : this._masterFd;
      if (ptySetRawMode(targetFd, Boolean(flag))) this._raw = Boolean(flag);
    }
    ref() {
      this._persistent = true;
      if (this._timer && typeof this._timer.ref === 'function') this._timer.ref();
      return this;
    }
    unref() {
      this._persistent = false;
      if (this._timer && typeof this._timer.unref === 'function') this._timer.unref();
      return this;
    }
    close() {
      if (this._closed) return;
      this._closed = true;
      this._stopPolling();
      if (this._slaveFd >= 0) { ptyClose(this._slaveFd); this._slaveFd = -1; }
      if (this._masterFd >= 0) { ptyClose(this._masterFd); this._masterFd = -1; }
      if (this._onExit) this._onExit(this, 0, null);
    }
    [Symbol.dispose]() { this.close(); }
    async [Symbol.asyncDispose]() { this.close(); }
  }
  bunApi.Terminal = Terminal;

  function spawnWithTerminal(argv, options) {
    if (typeof ptySpawn !== 'function') throw new Error('POSIX PTY spawn is unavailable on this platform');
    const ownsTerminal = !(options.terminal instanceof Terminal);
    const term = ownsTerminal ? new Terminal(typeof options.terminal === 'object' ? options.terminal : {}) : options.terminal;
    const pid = ptySpawn(JSON.stringify(argv.map(String)), options.cwd ? String(options.cwd) : '', term._slaveFd, term._masterFd);
    if (pid < 0) {
      if (ownsTerminal) term.close();
      throw new Error('Failed to spawn process in PTY');
    }
    // Close parent's copy of slaveFd so master gets EOF when child exits.
    if (term._slaveFd >= 0) { ptyClose(term._slaveFd); term._slaveFd = -1; }
    let exitCode = null;
    let killed = false;
    let resolveExited;
    const exited = new Promise((r) => { resolveExited = r; });
    const waitTimer = setInterval(() => {
      const res = ptyWait(pid);
      if (res !== null) {
        clearInterval(waitTimer);
        exitCode = res.exitCode;
        // Drain remaining bytes from PTY master before resolving exited.
        let drainReads = 0;
        while (drainReads++ < 32 && !term._closed && term._masterFd >= 0) {
          const hex = ptyRead(term._masterFd);
          if (!hex) break;
          if (term._onData) {
            const bytes = Buffer.from(hex, 'hex');
            term._onData(term, new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength));
          }
        }
        if (ownsTerminal) term.close();
        if (typeof options.onExit === 'function') options.onExit(proc, exitCode, null, null);
        resolveExited(exitCode);
      }
    }, 10);
    const proc = {
      pid,
      terminal: term,
      exited,
      get exitCode() { return exitCode; },
      get killed() { return killed; },
      kill(sig) {
        killed = true;
        const sigNum = typeof sig === 'number' ? sig : (sig === 'SIGKILL' ? 9 : 15);
        ptyKill(pid, sigNum);
      },
      ref() { term.ref(); },
      unref() { term.unref(); },
    };
    return proc;
  }
  globalThis.__home_tool_spawn_with_terminal = spawnWithTerminal;

  const prevSpawn = bunApi.spawn;
  bunApi.spawn = function spawn(cmd, opts) {
    let argv, options;
    if (Array.isArray(cmd)) { argv = cmd; options = opts || {}; }
    else if (cmd && typeof cmd === 'object' && Array.isArray(cmd.cmd)) { argv = cmd.cmd; options = cmd; }
    else if (typeof prevSpawn === 'function') return prevSpawn(cmd, opts);
    else throw new TypeError('Bun.spawn expects a command array or options object with cmd');

    if (options.terminal) return spawnWithTerminal(argv, options);
    if (typeof prevSpawn === 'function') return prevSpawn(cmd, opts);
    return bunApi.spawnSync(argv, options);
  };

  // Self-contained HTMLRewriter with zero external C library dependency (#199)
  function escapeHtmlText(str) {
    return String(str).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
  }
  function escapeHtmlAttr(str) {
    return String(str).replace(/"/g, '&quot;');
  }
  const VOID_TAGS = new Set(['area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'link', 'meta', 'param', 'source', 'track', 'wbr']);

  function matchSingleSelector(sel, tag, attrs) {
    const s = sel.trim();
    if (!s || s === '*') return true;
    let rest = s;
    const tagMatch = rest.match(/^[a-zA-Z][a-zA-Z0-9:-]*/);
    if (tagMatch) {
      if (tagMatch[0].toLowerCase() !== tag) return false;
      rest = rest.slice(tagMatch[0].length);
    }
    while (rest.length > 0) {
      if (rest[0] === '#') {
        const m = rest.match(/^#([a-zA-Z0-9_-]+)/);
        if (!m || attrs.get('id') !== m[1]) return false;
        rest = rest.slice(m[0].length);
      } else if (rest[0] === '.') {
        const m = rest.match(/^\.([a-zA-Z0-9_-]+)/);
        if (!m) return false;
        const classes = (attrs.get('class') || '').split(/\s+/);
        if (!classes.includes(m[1])) return false;
        rest = rest.slice(m[0].length);
      } else if (rest[0] === '[') {
        const end = rest.indexOf(']');
        if (end === -1) return false;
        const inner = rest.slice(1, end).trim();
        rest = rest.slice(end + 1);
        const eq = inner.indexOf('=');
        if (eq === -1) {
          if (!attrs.has(inner.toLowerCase())) return false;
        } else {
          let op = '=';
          let keyEnd = eq;
          if ('^$*~|'.includes(inner[eq - 1])) { op = inner[eq - 1] + '='; keyEnd = eq - 1; }
          const key = inner.slice(0, keyEnd).trim().toLowerCase();
          let val = inner.slice(eq + 1).trim();
          if ((val.startsWith('"') && val.endsWith('"')) || (val.startsWith("'") && val.endsWith("'"))) val = val.slice(1, -1);
          if (!attrs.has(key)) return false;
          const actual = attrs.get(key);
          if (op === '=' && actual !== val) return false;
          if (op === '^=' && !actual.startsWith(val)) return false;
          if (op === '$=' && !actual.endsWith(val)) return false;
          if (op === '*=' && !actual.includes(val)) return false;
        }
      } else {
        return false;
      }
    }
    return true;
  }

  function matchSelectorList(selector, stack, tag, attrs) {
    const groups = selector.split(',');
    for (let g = 0; g < groups.length; g++) {
      const expr = groups[g].trim();
      if (!expr) continue;
      if (expr.includes('>')) {
        const parts = expr.split('>').map((p) => p.trim());
        if (!matchSingleSelector(parts[parts.length - 1], tag, attrs)) continue;
        let ok = true;
        let idx = stack.length - 1;
        for (let p = parts.length - 2; p >= 0; p--) {
          if (idx < 0 || !matchSingleSelector(parts[p], stack[idx].tag, stack[idx].attrs)) { ok = false; break; }
          idx--;
        }
        if (ok) return true;
      } else if (/\s+/.test(expr)) {
        const parts = expr.split(/\s+/);
        if (!matchSingleSelector(parts[parts.length - 1], tag, attrs)) continue;
        let idx = stack.length - 1;
        let p = parts.length - 2;
        while (p >= 0 && idx >= 0) {
          if (matchSingleSelector(parts[p], stack[idx].tag, stack[idx].attrs)) p--;
          idx--;
        }
        if (p < 0) return true;
      } else if (matchSingleSelector(expr, tag, attrs)) {
        return true;
      }
    }
    return false;
  }

  const RAWTEXT_TAGS = new Set(['script', 'style', 'textarea', 'title', 'xmp', 'iframe', 'noembed', 'noframes']);
  const FOREIGN_ROOT_TAGS = new Set(['svg', 'math']);
  const HTML_INTEGRATION_TAGS = new Set(['foreignobject', 'desc', 'title']);

  function isHtmlSpace(code) {
    return code === 32 || code === 9 || code === 10 || code === 13 || code === 12;
  }

  function isAsciiAlpha(code) {
    return (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
  }

  function parseOpeningTag(html, pos) {
    const len = html.length;
    let i = pos + 1;
    const tagStart = i;
    while (i < len) {
      const ch = html.charCodeAt(i);
      if (isHtmlSpace(ch) || ch === 47 || ch === 62) break; // space, '/', '>'
      i++;
    }
    const tagText = html.slice(tagStart, i);
    const origTag = tagText.toLowerCase();
    const attrs = new Map();
    // Each attribute as written, so editing one leaves the others' text alone.
    const written = [];
    let selfClosing = false;
    while (i < len) {
      while (i < len && isHtmlSpace(html.charCodeAt(i))) i++;
      if (i >= len) return null;
      const ch = html.charCodeAt(i);
      if (ch === 62) { // '>'
        return { origTag, tagText, attrs, written, selfClosing, end: i + 1 };
      }
      if (ch === 47) { // '/'
        if (i + 1 < len && html.charCodeAt(i + 1) === 62) {
          selfClosing = true;
          return { origTag, tagText, attrs, written, selfClosing, end: i + 2 };
        }
        i++;
        continue;
      }
      const nameStart = i;
      while (i < len) {
        const nc = html.charCodeAt(i);
        if (isHtmlSpace(nc) || nc === 61 || nc === 62 || nc === 47) break; // space, '=', '>', '/'
        i++;
      }
      const attrText = html.slice(nameStart, i);
      const attrName = attrText.toLowerCase();
      let attrEnd = i;
      while (i < len && isHtmlSpace(html.charCodeAt(i))) i++;
      let attrVal = '';
      if (i < len && html.charCodeAt(i) === 61) { // '='
        i++;
        while (i < len && isHtmlSpace(html.charCodeAt(i))) i++;
        if (i < len) {
          const q = html.charCodeAt(i);
          if (q === 34 || q === 39) { // '"' or '\''
            i++;
            const valStart = i;
            const closeIdx = html.indexOf(q === 34 ? '"' : "'", i);
            if (closeIdx === -1) return null;
            attrVal = html.slice(valStart, closeIdx);
            i = closeIdx + 1;
          } else {
            const valStart = i;
            while (i < len) {
              const vc = html.charCodeAt(i);
              if (isHtmlSpace(vc) || vc === 62) break;
              i++;
            }
            attrVal = html.slice(valStart, i);
          }
        }
        attrEnd = i;
      }
      if (attrName.length > 0) {
        written.push({ name: attrName, text: attrText, value: attrVal, raw: html.slice(nameStart, attrEnd) });
        if (!attrs.has(attrName)) attrs.set(attrName, attrVal);
      }
    }
    return null;
  }

  function findRawTextClose(html, start, tagName) {
    const len = html.length;
    const tlen = tagName.length;
    let search = start;
    while (search < len) {
      const idx = html.indexOf('</', search);
      if (idx === -1) return -1;
      const after = idx + 2 + tlen;
      if (after <= len && html.slice(idx + 2, after).toLowerCase() === tagName) {
        if (after === len) return idx;
        const nextCh = html.charCodeAt(after);
        if (isHtmlSpace(nextCh) || nextCh === 47 || nextCh === 62) {
          return idx;
        }
      }
      search = idx + 2;
    }
    return -1;
  }

  function isInForeignContent(stack) {
    for (let i = stack.length - 1; i >= 0; i--) {
      const t = stack[i].origTag;
      if (HTML_INTEGRATION_TAGS.has(t)) return false;
      if (FOREIGN_ROOT_TAGS.has(t)) return true;
    }
    return false;
  }

  function validateHtmlRewriterSelector(selector) {
    const s = selector.trim();
    if (!s) throw new SyntaxError('Selector cannot be empty');
    if (s.includes('<<<') || s.startsWith('..')) {
      throw new SyntaxError(`Invalid CSS selector: ${selector}`);
    }
    let quote = '';
    let bracketDepth = 0;
    let parenDepth = 0;
    for (let i = 0; i < s.length; i++) {
      const ch = s[i];
      if (quote) {
        if (ch === '\\') { i++; continue; }
        if (ch === quote) quote = '';
        continue;
      }
      if (ch === '"' || ch === "'") { quote = ch; continue; }
      if (ch === '[') { bracketDepth++; continue; }
      if (ch === ']') {
        bracketDepth--;
        if (bracketDepth < 0) throw new SyntaxError(`Invalid CSS selector: ${selector}`);
        continue;
      }
      if (ch === '(') { parenDepth++; continue; }
      if (ch === ')') {
        parenDepth--;
        if (parenDepth < 0) throw new SyntaxError(`Invalid CSS selector: ${selector}`);
        continue;
      }
    }
    if (quote || bracketDepth !== 0 || parenDepth !== 0) {
      throw new SyntaxError(`Invalid CSS selector: ${selector}`);
    }
    if (s.endsWith(':') || s.endsWith('::') || s.endsWith(',') || s.endsWith('>') || s.endsWith('+') || s.endsWith('~')) {
      throw new SyntaxError(`Invalid CSS selector: ${selector}`);
    }
  }

  function rewriteHtmlString(html, elementHandlers, docHandlers, syncMode = true) {
    const rewriter = createHtmlRewriter(elementHandlers, docHandlers, syncMode);
    return rewriter.write(html, true);
  }

  // Rewrites HTML that arrives in pieces. `write` returns the output that is
  // ready and keeps an unfinished tag, comment or doctype for the next piece;
  // the open elements carry over, so selectors and end tags see all of it.
  function createHtmlRewriter(elementHandlers, docHandlers, syncMode = false) {
    const checkHandlerResult = (res) => {
      if (syncMode && res && typeof res.then === 'function') {
        res.then(undefined, () => {});
        throw new TypeError('Async handlers are not supported in synchronous HTMLRewriter.transform');
      }
    };
    let html = '';
    let final = false;
    let out = '';
    const stack = [];
    let pos = 0;
    let len = 0;
    // The raw text element (`<script>`, `<style>`, …) being read, if any.
    let rawTag = null;
    // A piece of the current text node went out before its end was known.
    let textOpen = false;
    const fmt = (content, opts) => (opts && opts.html ? String(content) : escapeHtmlText(content));

    function emitText(text, last = true) {
      const continues = textOpen;
      if (!text && !(continues && last)) return;
      textOpen = !last;
      if (stack.some((f) => f.dropInner)) return;
      const chunk = {
        text,
        lastInTextNode: last,
        removed: false,
        _before: '',
        _after: '',
        _replaced: null,
        before(c, o) { this._before += fmt(c, o); return this; },
        after(c, o) { this._after += fmt(c, o); return this; },
        replace(c, o) { this._replaced = fmt(c, o); this.removed = true; return this; },
        remove() { this._replaced = ''; this.removed = true; return this; },
      };
      const seenText = new Set();
      for (const f of stack) {
        for (const h of f.handlers) {
          if (typeof h.text === 'function' && !seenText.has(h)) {
            seenText.add(h);
            checkHandlerResult(h.text(chunk));
          }
        }
      }
      for (const dh of docHandlers) if (typeof dh.text === 'function') checkHandlerResult(dh.text(chunk));
      out += chunk._before + (chunk._replaced !== null ? chunk._replaced : text) + chunk._after;
      chunk.removed = undefined;
      chunk.lastInTextNode = undefined;
    }

    function isMarkupStart(idx) {
      if (idx + 1 >= len) return false;
      const next = html.charCodeAt(idx + 1);
      if (isAsciiAlpha(next)) return true;
      if (next === 47) return idx + 2 < len && isAsciiAlpha(html.charCodeAt(idx + 2)); // '</a'
      if (next === 33) { // '!'
        return html.startsWith('<!--', idx) || /^<!doctype\b/i.test(html.slice(idx, idx + 12));
      }
      return false;
    }

    // Whether the text ends inside something that may still become markup.
    function mayBecomeMarkup(idx) {
      const rest = html.slice(idx, idx + 10).toLowerCase();
      return rest.length === len - idx && (rest === '</' || '<!--'.startsWith(rest) || '<!doctype'.startsWith(rest));
    }

    // Where `</tag` starts in the text read so far, or where it may start.
    function rawTextEnd() {
      const found = findRawTextClose(html, pos, rawTag);
      if (found !== -1 || final) return found;
      const close = `</${rawTag}`;
      for (let i = Math.max(pos, len - close.length); i < len; i++) {
        if (html.charCodeAt(i) === 60 && close.startsWith(html.slice(i).toLowerCase())) return i;
      }
      return -1;
    }

    function readRawText() {
      const closeIdx = rawTextEnd();
      const end = closeIdx === -1 ? len : closeIdx;
      // The name may go on in the next piece: `</script` + `s>`.
      const closed = closeIdx !== -1 && (final || end + 2 + rawTag.length < len);
      emitText(html.slice(pos, end), final || closed);
      pos = end;
      if (closed) rawTag = null;
      return closed;
    }

    function scan() {
      while (pos < len) {
        if (rawTag !== null && !readRawText()) return;
        let lt = html.indexOf('<', pos);
        while (lt !== -1 && !isMarkupStart(lt)) {
          if (!final && mayBecomeMarkup(lt)) {
            emitText(html.slice(pos, lt), false);
            pos = lt;
            return;
          }
          lt = html.indexOf('<', lt + 1);
        }
        if (lt === -1) {
          emitText(html.slice(pos), final);
          pos = len;
          break;
        }
        if (lt > pos || textOpen) {
          emitText(html.slice(pos, lt));
          pos = lt;
        }
        // Comment
        if (html.startsWith('<!--', pos)) {
          const end = html.indexOf('-->', pos + 4);
          if (end === -1 && !final) return;
          const closePos = end === -1 ? len : end + 3;
          const body = end === -1 ? html.slice(pos + 4) : html.slice(pos + 4, end);
          pos = closePos;
          if (!stack.some((f) => f.dropInner)) {
            const comment = {
              text: body,
              removed: false,
              _before: '',
              _after: '',
              _replaced: null,
              before(c, o) { this._before += fmt(c, o); return this; },
              after(c, o) { this._after += fmt(c, o); return this; },
              replace(c, o) { this._replaced = fmt(c, o); this.removed = true; return this; },
              remove() { this._replaced = ''; this.removed = true; return this; },
            };
            const seenComments = new Set();
            for (const f of stack) {
              for (const h of f.handlers) {
                if (typeof h.comments === 'function' && !seenComments.has(h)) {
                  seenComments.add(h);
                  checkHandlerResult(h.comments(comment));
                }
              }
            }
            for (const dh of docHandlers) if (typeof dh.comments === 'function') checkHandlerResult(dh.comments(comment));
            out += comment._before + (comment._replaced !== null ? comment._replaced : `<!--${comment.text}-->`) + comment._after;
          }
          continue;
        }
        // Doctype
        if (/^<!doctype\b/i.test(html.slice(pos, pos + 12))) {
          const gt = html.indexOf('>', pos);
          if (gt === -1 && !final) return;
          const raw = gt === -1 ? html.slice(pos) : html.slice(pos, gt + 1);
          pos = gt === -1 ? len : gt + 1;
          const nameMatch = /^<!doctype\s+([^\s>]+)/i.exec(raw);
          let dtRemoved = false;
          const dt = {
            name: nameMatch ? nameMatch[1].toLowerCase() : 'html',
            publicId: null,
            systemId: null,
            get removed() { return dtRemoved; },
            remove() { dtRemoved = true; return this; },
          };
          for (const dh of docHandlers) if (typeof dh.doctype === 'function') checkHandlerResult(dh.doctype(dt));
          if (!dtRemoved) out += raw;
          continue;
        }

        // Closing tag
        if (html.charCodeAt(pos + 1) === 47) {
          const gt = html.indexOf('>', pos + 2);
          if (gt === -1) {
            if (!final) return;
            emitText(html.slice(pos));
            pos = len;
            break;
          }
          const closeText = html.slice(pos, gt + 1);
          const closeName = closeText.slice(2, -1).match(/^[^\s/]*/)[0].toLowerCase();
          pos = gt + 1;
          let matchIdx = -1;
          for (let i = stack.length - 1; i >= 0; i--) {
            if (stack[i].origTag === closeName) { matchIdx = i; break; }
          }
          if (matchIdx !== -1) {
            // One end tag closes every element still open inside its own, and
            // stands for all of them: none gets an end tag the page never had.
            let shown = false;
            let before = '';
            let after = '';
            let renamed = null;
            let removed = false;
            while (stack.length - 1 >= matchIdx) {
              const frame = stack.pop();
              if (stack.some((f) => f.dropInner)) continue;
              shown = true;
              if (frame.renamed) renamed = frame.tag;
              if (frame.removeAll) {
                removed = true;
              } else {
                before += frame.append;
                if (frame.keepContentOnly) {
                  removed = true;
                } else {
                  const endTag = {
                    get name() { return renamed === null ? closeName : renamed; },
                    set name(v) { renamed = String(v); },
                    before(c, o) { before += fmt(c, o); return this; },
                    after(c, o) { after += fmt(c, o); return this; },
                    remove() { removed = true; return this; },
                  };
                  for (const fn of frame.endTagHandlers) checkHandlerResult(fn(endTag));
                }
              }
              after += frame.after;
            }
            if (shown) out += before + (removed ? '' : renamed === null ? closeText : `</${renamed}>`) + after;
          } else if (!stack.some((f) => f.dropInner)) {
            out += closeText;
          }
          continue;
        }

        // Opening tag
        const parsed = parseOpeningTag(html, pos);
        if (!parsed) {
          if (!final) return;
          emitText(html.slice(pos));
          pos = len;
          break;
        }
        const { origTag, tagText, attrs, written, selfClosing, end } = parsed;
        const openText = html.slice(pos, end);
        pos = end;
        const inForeign = isInForeignContent(stack);
        const isVoid = VOID_TAGS.has(origTag) || (selfClosing && inForeign);
        const namespaceURI = (inForeign || origTag === 'svg')
          ? 'http://www.w3.org/2000/svg'
          : (origTag === 'math' ? 'http://www.w3.org/1998/Math/MathML' : 'http://www.w3.org/1999/xhtml');

        const matched = [];
        for (let i = 0; i < elementHandlers.length; i++) {
          if (matchSelectorList(elementHandlers[i].selector, stack, origTag, attrs)) {
            matched.push(elementHandlers[i].handlers);
          }
        }

        let attrsChanged = false;
        const frame = {
          origTag,
          tag: origTag,
          renamed: false,
          attrs,
          handlers: matched,
          before: '',
          after: '',
          prepend: '',
          append: '',
          innerReplacement: null,
          removeAll: false,
          keepContentOnly: false,
          dropInner: false,
          endTagHandlers: [],
        };

        const suppressed = stack.some((f) => f.dropInner);
        if (!suppressed && matched.length > 0) {
          const el = {
            get tagName() { return frame.tag; },
            set tagName(v) { frame.tag = String(v); frame.renamed = true; },
            get removed() { return frame.removeAll || frame.keepContentOnly; },
            selfClosing,
            canHaveContent: !isVoid,
            namespaceURI,
            get attributes() { return frame.attrs.entries(); },
            getAttribute(name) { const k = String(name).toLowerCase(); return frame.attrs.has(k) ? frame.attrs.get(k) : null; },
            hasAttribute(name) { return frame.attrs.has(String(name).toLowerCase()); },
            setAttribute(name, val) {
              const k = String(name).toLowerCase();
              const value = String(val);
              frame.attrs.set(k, value);
              const old = written.find((a) => a.name === k);
              const text = old ? old.text : k;
              const next = { name: k, text, value, raw: `${text}="${escapeHtmlAttr(value)}"` };
              if (old) written[written.indexOf(old)] = next;
              else written.push(next);
              attrsChanged = true;
              return this;
            },
            removeAttribute(name) {
              const k = String(name).toLowerCase();
              const at = written.findIndex((a) => a.name === k);
              if (at === -1) return this;
              written.splice(at, 1);
              frame.attrs.delete(k);
              const repeated = written.find((a) => a.name === k);
              if (repeated) frame.attrs.set(k, repeated.value);
              attrsChanged = true;
              return this;
            },
            before(c, o) { frame.before += fmt(c, o); return this; },
            after(c, o) { frame.after += fmt(c, o); return this; },
            prepend(c, o) { frame.prepend += fmt(c, o); return this; },
            append(c, o) { frame.append += fmt(c, o); return this; },
            setInnerContent(c, o) { frame.innerReplacement = fmt(c, o); frame.dropInner = true; return this; },
            replace(c, o) { frame.before += fmt(c, o); frame.removeAll = true; frame.dropInner = true; return this; },
            remove() { frame.removeAll = true; frame.dropInner = true; return this; },
            removeAndKeepContent() { frame.keepContentOnly = true; return this; },
            onEndTag(cb) {
              if (typeof cb !== 'function') throw new TypeError('Expected a function');
              if (isVoid) throw new Error('No end tag.');
              frame.endTagHandlers = [cb];
              return this;
            },
          };
          for (const h of matched) if (typeof h.element === 'function') checkHandlerResult(h.element(el));
        }

        if (!suppressed) {
          let openHtml = '';
          if (!frame.removeAll && !frame.keepContentOnly) {
            openHtml = attrsChanged || frame.renamed
              ? `<${[frame.renamed ? frame.tag : tagText, ...written.map((a) => a.raw)].join(' ')}${selfClosing ? ' />' : '>'}`
              : openText;
          }
          out += frame.before + openHtml + frame.prepend;
          if (frame.innerReplacement !== null && !frame.removeAll) {
            out += frame.innerReplacement;
          }
          if (isVoid) {
            out += frame.append + frame.after;
          }
        }
        if (!isVoid) {
          stack.push(frame);
          if (!inForeign && RAWTEXT_TAGS.has(origTag)) rawTag = origTag;
        }
      }
    }

    return {
      write(text, last) {
        html = html.slice(pos) + text;
        pos = 0;
        len = html.length;
        final = last;
        scan();
        if (final) {
          emitText('');
          const docEnd = {
            _append: '',
            append(c, o) { this._append += fmt(c, o); return this; },
          };
          for (const dh of docHandlers) if (typeof dh.end === 'function') checkHandlerResult(dh.end(docEnd));
          out += docEnd._append;
        }
        const ready = out;
        out = '';
        return ready;
      },
    };
  }

  class HTMLRewriter {
    constructor() {
      this._elementHandlers = [];
      this._docHandlers = [];
    }
    on(selector, handlers) {
      if (typeof selector !== 'string') throw new TypeError('HTMLRewriter selector must be a string');
      if (!handlers || typeof handlers !== 'object') throw new TypeError('Expected object for HTMLRewriter handlers');
      validateHtmlRewriterSelector(selector);
      this._elementHandlers.push({ selector, handlers });
      return this;
    }
    onDocument(handlers) {
      if (!handlers || typeof handlers !== 'object') throw new TypeError('Expected object for HTMLRewriter document handlers');
      this._docHandlers.push(handlers);
      return this;
    }
    transform(input) {
      const elemHandlers = this._elementHandlers.slice();
      const docHandlers = this._docHandlers.slice();
      if (typeof input === 'string') {
        return rewriteHtmlString(input, elemHandlers, docHandlers);
      }
      if (input instanceof ArrayBuffer || ArrayBuffer.isView(input)) {
        const bytes = input instanceof ArrayBuffer ? new Uint8Array(input) : new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
        const rewritten = rewriteHtmlString(Buffer.from(bytes).toString('utf8'), elemHandlers, docHandlers);
        return Buffer.from(rewritten, 'utf8');
      }
      if (input && typeof input === 'object' && typeof input.text === 'function') {
        const RespCtor = globalThis.Response;
        const status = typeof input.status === 'number' ? input.status : 200;
        const statusText = typeof input.statusText === 'string' ? input.statusText : '';
        const headers = new globalThis.Headers(input.headers);
        headers.delete('content-length');
        const syncBytes = typeof input[Symbol.for('home.responseSyncBytes')] === 'function'
          ? input[Symbol.for('home.responseSyncBytes')] ()
          : (input._bodyBytes instanceof Uint8Array ? input._bodyBytes : null);
        if (syncBytes) {
          const rewritten = rewriteHtmlString(Buffer.from(syncBytes.buffer, syncBytes.byteOffset, syncBytes.byteLength).toString('utf8'), elemHandlers, docHandlers, false);
          return new RespCtor(rewritten, { status, statusText, headers });
        }
        const body = input.body;
        const reader = body && typeof body.getReader === 'function' ? body.getReader() : null;
        const rewriter = createHtmlRewriter(elemHandlers, docHandlers);
        const decoder = new TextDecoder();
        const encoder = new TextEncoder();
        const stream = new globalThis.ReadableStream({
          async pull(controller) {
            try {
              // Read on until there is output, so a piece that ends inside a
              // tag does not leave the consumer without an answer.
              for (;;) {
                const piece = reader ? await reader.read() : { done: true };
                const text = piece.done
                  ? decoder.decode()
                  : typeof piece.value === 'string' ? piece.value : decoder.decode(piece.value, { stream: true });
                const ready = rewriter.write(text, piece.done);
                if (ready.length > 0) controller.enqueue(encoder.encode(ready));
                if (piece.done) return controller.close();
                if (ready.length > 0) return;
              }
            } catch (err) {
              if (reader) Promise.resolve(reader.cancel(err)).catch(() => {});
              controller.error(err);
            }
          },
          cancel(reason) {
            return reader ? reader.cancel(reason) : undefined;
          },
        });
        return new RespCtor(stream, { status, statusText, headers });
      }
      throw new TypeError('Expected Response or Body for HTMLRewriter.transform');
    }
  }
  bunApi.HTMLRewriter = HTMLRewriter;
  globalThis.HTMLRewriter = HTMLRewriter;

  // =========================================================================
  // Native Bun.SQL / Bun.sql (#205) — adapter inference, URL/env normalization,
  // parameterized tagged templates, transactions, savepoints, and SQLite engine
  // =========================================================================
  class SQLError extends Error {
    constructor(message, code = 'ERR_SQL_ERROR') {
      super(message);
      this.name = 'SQLError';
      this.code = code;
    }
  }
  class SQLiteError extends SQLError {
    constructor(message, code = 'SQLITE_ERROR') {
      super(message, code);
      this.name = 'SQLiteError';
    }
  }
  class PostgresError extends SQLError {
    constructor(message, code = 'ERR_POSTGRES_ERROR') {
      super(message, code);
      this.name = 'PostgresError';
    }
  }

  function normalizeSqlOptions(input, extraOptions) {
    const env = (globalThis.process && globalThis.process.env) || {};
    let opts = {};
    let urlStr = null;
    if (extraOptions && typeof extraOptions === 'object') {
      Object.assign(opts, extraOptions);
    }
    if (typeof input === 'string') {
      urlStr = input;
    } else if (input instanceof URL) {
      urlStr = input.href;
    } else if (input && typeof input === 'object') {
      opts = Object.assign({}, input, opts);
      if (typeof opts.url === 'string') urlStr = opts.url;
      else if (opts.url instanceof URL) urlStr = opts.url.href;
    } else if (input === undefined || input === null) {
      if (typeof opts.url === 'string') urlStr = opts.url;
      else if (opts.url instanceof URL) urlStr = opts.url.href;
    }

    let adapter = opts.adapter || null;
    if (adapter === 'postgresql') adapter = 'postgres';
    if (adapter === 'mysql2' || adapter === 'mariadb') adapter = 'mysql';
    let filename = opts.filename || null;
    let hostname = opts.hostname || opts.host || null;
    let port = opts.port !== undefined && opts.port !== null ? Number(opts.port) : null;
    let database = opts.database || opts.db || null;
    let username = opts.username || opts.user || null;
    let password = opts.password !== undefined ? opts.password : (opts.pass !== undefined ? opts.pass : null);
    let tls = opts.tls !== undefined ? opts.tls : (opts.ssl !== undefined ? opts.ssl : false);
    let sslMode = tls ? 2 : 0;
    let path = opts.path || null;
    let readonly = opts.readonly !== undefined ? Boolean(opts.readonly) : undefined;
    let create = opts.create !== undefined ? Boolean(opts.create) : undefined;

    const applySqliteQuery = (rawPath) => {
      const qIdx = rawPath.indexOf('?');
      if (qIdx === -1) return rawPath;
      const base = rawPath.slice(0, qIdx);
      const qStr = rawPath.slice(qIdx + 1);
      for (const pair of qStr.split('&')) {
        const eq = pair.indexOf('=');
        const k = eq === -1 ? pair : pair.slice(0, eq);
        const v = eq === -1 ? '' : pair.slice(eq + 1);
        if (k === 'mode') {
          if (v === 'ro') {
            if (readonly === undefined) readonly = true;
          } else if (v === 'rw') {
            if (readonly === undefined) readonly = false;
          } else if (v === 'rwc') {
            if (readonly === undefined) readonly = false;
            if (create === undefined) create = true;
          }
        }
      }
      return base;
    };

    let forcedAdapterFromEnv = null;
    let forcedTlsFromEnv = false;
    if (urlStr === null && !filename) {
      const pickEnvUrl = (pairs) => {
        for (let i = 0; i < pairs.length; i++) {
          const [key, envAdapter, isTls] = pairs[i];
          const val = env[key];
          if (typeof val === 'string' && val.length > 0) {
            urlStr = val;
            if (envAdapter) forcedAdapterFromEnv = envAdapter;
            if (isTls) forcedTlsFromEnv = true;
            return true;
          }
        }
        return false;
      };
      if (adapter === 'mysql') {
        pickEnvUrl([
          ['TLS_MYSQL_DATABASE_URL', 'mysql', true],
          ['TLS_MARIADB_DATABASE_URL', 'mysql', true],
          ['MYSQL_URL', 'mysql', false],
          ['MYSQLURL', 'mysql', false],
          ['MARIADB_URL', 'mysql', false],
          ['MARIADBURL', 'mysql', false],
        ]);
      } else if (adapter === 'postgres') {
        pickEnvUrl([
          ['TLS_POSTGRES_DATABASE_URL', 'postgres', true],
          ['POSTGRES_URL', 'postgres', false],
          ['PGURL', 'postgres', false],
          ['PG_URL', 'postgres', false],
          ['TLS_DATABASE_URL', null, true],
          ['DATABASE_URL', null, false],
          ['DATABASEURL', null, false],
        ]);
      } else if (!adapter && !hostname && !port && !database && !username && password === null && !path && readonly === undefined && create === undefined) {
        pickEnvUrl([
          ['TLS_POSTGRES_DATABASE_URL', 'postgres', true],
          ['POSTGRES_URL', 'postgres', false],
          ['PGURL', 'postgres', false],
          ['PG_URL', 'postgres', false],
          ['TLS_MYSQL_DATABASE_URL', 'mysql', true],
          ['TLS_MARIADB_DATABASE_URL', 'mysql', true],
          ['MYSQL_URL', 'mysql', false],
          ['MYSQLURL', 'mysql', false],
          ['MARIADB_URL', 'mysql', false],
          ['MARIADBURL', 'mysql', false],
          ['TLS_DATABASE_URL', null, true],
          ['DATABASE_URL', null, false],
          ['DATABASEURL', null, false],
          ['SQLITE_URL', 'sqlite', false],
          ['SQLITEURL', 'sqlite', false],
        ]);
      }
    }

    if (forcedTlsFromEnv) {
      if (!tls) tls = true;
      sslMode = 2;
    }
    if (forcedAdapterFromEnv && !adapter) {
      adapter = forcedAdapterFromEnv;
    }

    const parseNetworkUrl = (rawUrl, effectiveAdapter) => {
      const hasProto = /^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//.test(rawUrl);
      const parseStr = hasProto ? rawUrl : `${effectiveAdapter === 'mysql' ? 'mysql' : 'postgres'}://${rawUrl}`;
      const u = new URL(parseStr);
      const proto = u.protocol.replace(/:$/, '').toLowerCase();
      if (!adapter) {
        if (proto.startsWith('mysql') || proto === 'mariadb') adapter = 'mysql';
        else adapter = 'postgres';
      }
      if (!hostname && u.hostname) hostname = u.hostname;
      if (port === null && u.port) port = Number(u.port);
      if (!database && u.pathname && u.pathname !== '/') {
        database = decodeURIComponent(u.pathname.replace(/^\//, ''));
      }
      if (!username && u.username) username = decodeURIComponent(u.username);
      if (password === null && u.password) password = decodeURIComponent(u.password);
      const sslParam = u.searchParams.get('sslmode') || u.searchParams.get('ssl');
      if (sslParam) {
        if (sslParam === 'disable' || sslParam === 'false' || sslParam === '0') {
          tls = false;
          sslMode = 0;
        } else if (sslParam === 'prefer') {
          tls = { rejectUnauthorized: false };
          sslMode = 1;
        } else if (sslParam === 'require' || sslParam === 'true' || sslParam === '1') {
          tls = { rejectUnauthorized: false };
          sslMode = 2;
        } else if (sslParam === 'verify-ca') {
          tls = { rejectUnauthorized: true };
          sslMode = 3;
        } else if (sslParam === 'verify-full') {
          tls = { rejectUnauthorized: true };
          sslMode = 4;
        }
      }
      const sock = u.searchParams.get('host') || u.searchParams.get('socketPath');
      if (!path && sock && sock.startsWith('/')) path = sock;
    };

    const parseSqliteUrl = (rawUrl) => {
      if (/^sqlite(?:\+[^:]*)?:\/\//i.test(rawUrl)) {
        const rest = applySqliteQuery(rawUrl.replace(/^sqlite(?:\+[^:]*)?:\/\//i, ''));
        filename = filename || (rest === '' || rest === ':memory:' ? ':memory:' : rest);
      } else if (/^sqlite:/i.test(rawUrl)) {
        const rest = applySqliteQuery(rawUrl.slice(7));
        filename = filename || (rest === '' || rest === ':memory:' ? ':memory:' : rest);
      } else if (/^file:\/\//i.test(rawUrl)) {
        const baseUrl = applySqliteQuery(rawUrl);
        let rest;
        try {
          if (bunApi && typeof bunApi.fileURLToPath === 'function') {
            rest = bunApi.fileURLToPath(baseUrl);
          } else if (urlApi && typeof urlApi.fileURLToPath === 'function') {
            rest = urlApi.fileURLToPath(baseUrl);
          } else {
            rest = baseUrl.slice(7);
          }
        } catch {
          rest = baseUrl.slice(7);
        }
        filename = filename || (rest === '' ? ':memory:' : rest);
      } else if (/^file:/i.test(rawUrl)) {
        const rest = applySqliteQuery(rawUrl.slice(5));
        filename = filename || (rest === '' ? ':memory:' : rest);
      } else {
        const rest = applySqliteQuery(rawUrl);
        filename = filename || (rest === '' ? ':memory:' : rest);
      }
    };

    if (urlStr !== null) {
      if (adapter === 'sqlite') {
        if (!/^(postgres|postgresql|mysql|mysql2|mariadb):\/\//i.test(urlStr)) {
          parseSqliteUrl(urlStr);
        }
      } else if (/^unix:\/\//i.test(urlStr)) {
        const qIdx = urlStr.indexOf('?');
        const sockPath = (qIdx === -1 ? urlStr : urlStr.slice(0, qIdx)).slice(7);
        path = path || sockPath;
        if (!adapter) adapter = 'postgres';
      } else if (/^sqlite(?:\+[^:]*)?:/i.test(urlStr) || /^file:/i.test(urlStr)) {
        adapter = adapter || 'sqlite';
        parseSqliteUrl(urlStr);
      } else if (/^(postgres|postgresql|mysql|mysql2|mariadb):\/\//i.test(urlStr)) {
        parseNetworkUrl(urlStr, adapter || 'postgres');
      } else if (urlStr === ':memory:' || (!adapter && !/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//.test(urlStr) && (urlStr === '' || ((urlStr.endsWith('.sqlite') || urlStr.endsWith('.sqlite3') || urlStr.endsWith('.db')) && (!urlStr.includes('/') || urlStr.startsWith('/') || urlStr.startsWith('./') || urlStr.startsWith('../') || urlStr.startsWith('~/')))) && !urlStr.includes('@'))) {
        adapter = adapter || 'sqlite';
        parseSqliteUrl(urlStr);
      } else {
        // URL without protocol (e.g. "user:pass@host/db" or "host:3306/db") defaults to postgres unless adapter set
        adapter = adapter || 'postgres';
        parseNetworkUrl(urlStr, adapter);
      }
    }

    if (!adapter) {
      if (filename || readonly !== undefined || create !== undefined) adapter = 'sqlite';
      else if (hostname || port || database || username || password !== null || path || env.PGHOST || env.PGDATABASE) adapter = 'postgres';
      else if (env.MYSQL_HOST || env.MYSQL_DATABASE) adapter = 'mysql';
      else { adapter = 'postgres'; }
    }
    if (adapter === 'postgres') {
      hostname = hostname || env.PGHOST || 'localhost';
      port = port || Number(env.PGPORT || 5432);
      username = username || env.PGUSER || env.USER || 'postgres';
      database = database || env.PGDATABASE || username || 'postgres';
      if (password === null && env.PGPASSWORD !== undefined) password = env.PGPASSWORD;
    } else if (adapter === 'mysql' || adapter === 'mariadb') {
      adapter = 'mysql';
      hostname = hostname || env.MYSQL_HOST || 'localhost';
      port = port || Number(env.MYSQL_PORT || 3306);
      username = username || env.MYSQL_USER || env.MYSQL_USERNAME || env.USER || 'root';
      database = database || env.MYSQL_DATABASE || 'mysql';
      if (password === null && env.MYSQL_PASSWORD !== undefined) password = env.MYSQL_PASSWORD;
    } else {
      adapter = 'sqlite';
      filename = filename || ':memory:';
    }
    return {
      adapter,
      filename,
      hostname,
      port,
      database,
      username,
      password,
      tls,
      sslMode,
      path,
      readonly,
      create,
      url: urlStr,
      max: opts.max !== undefined ? opts.max : 20,
      idleTimeout: opts.idleTimeout !== undefined ? opts.idleTimeout : 0,
      maxLifetime: opts.maxLifetime !== undefined ? opts.maxLifetime : 0,
      connectionTimeout: opts.connectionTimeout !== undefined ? opts.connectionTimeout : 30,
      bigint: Boolean(opts.bigint),
    };
  }

  const kSqlHelper = Symbol('home.sql.helper');
  function buildParameterizedSql(strings, values) {
    let sqlText = '';
    const params = [];
    for (let i = 0; i < strings.length; i++) {
      sqlText += strings[i];
      if (i < values.length) {
        const v = values[i];
        if (v && typeof v === 'object' && v[kSqlHelper]) {
          if (v.kind === 'raw') {
            sqlText += v.text;
            for (const p of v.params) params.push(p);
          } else if (v.kind === 'values') {
            const prevTrim = sqlText.trimEnd();
            const prevUpper = prevTrim.toUpperCase();
            const isIn = /\bIN$/i.test(prevTrim);
            const isUpdate = !isIn && (
              /\bSET$/i.test(prevTrim) ||
              (/^\s*UPDATE\b/i.test(prevTrim) && (/\bSET\b[\s\S]*,\s*$/i.test(prevTrim) || !/\bSET\b/i.test(prevTrim)))
            );
            if (isUpdate) {
              if (v.data === null || v.data === undefined) {
                throw new SyntaxError('Cannot use null or undefined as an item in UPDATE helper');
              }
              let obj = v.data;
              if (Array.isArray(obj)) {
                if (obj.length === 0 || obj.some(item => item === null || item === undefined)) {
                  throw new SyntaxError('Cannot use null or undefined as an item in UPDATE helper');
                }
                obj = obj[0];
              }
              if (!obj || typeof obj !== 'object') {
                throw new SyntaxError('Cannot use null or undefined as an item in UPDATE helper');
              }
              const cols = v.cols || Object.keys(obj);
              const sets = [];
              for (const col of cols) {
                const val = obj[col];
                if (val === undefined) continue;
                sets.push(`"${String(col).replace(/"/g, '""')}" = ?`);
                params.push(val);
              }
              if (sets.length === 0) {
                throw new SyntaxError('Update needs to have at least one column');
              }
              const needsSet = !/\bSET\b/i.test(prevTrim);
              const sep = sqlText.length > 0 && !/\s$/.test(sqlText) ? ' ' : '';
              sqlText += sep + (needsSet ? 'SET ' : '') + sets.join(', ');
            } else if (isIn) {
              const items = Array.isArray(v.data) ? v.data : (v.data && typeof v.data === 'object' ? Object.values(v.data) : [v.data]);
              const colKey = v.cols && v.cols.length > 0 ? v.cols[0] : null;
              if (colKey !== null) {
                for (const item of items) {
                  if (item === null) {
                    throw new SyntaxError('Cannot use null as an item in WHERE IN helper with a column');
                  }
                  if (item === undefined) {
                    params.push(null);
                  } else if (typeof item === 'object') {
                    const val = item[colKey];
                    params.push(val === undefined ? null : val);
                  } else {
                    params.push(item);
                  }
                }
              } else {
                for (const item of items) {
                  params.push(item === undefined ? null : item);
                }
              }
              const sep = sqlText.length > 0 && !/\s$/.test(sqlText) ? ' ' : '';
              sqlText += sep + '(' + items.map(() => '?').join(', ') + ')';
            } else {
              const rows = Array.isArray(v.data) ? v.data : [v.data];
              if (rows.some(r => r === null || r === undefined)) {
                throw new SyntaxError('Cannot use null or undefined as an item in INSERT helper');
              }
              const cols = v.cols || (rows[0] && typeof rows[0] === 'object' ? Object.keys(rows[0]) : []);
              const colList = cols.map(c => `"${String(c).replace(/"/g, '""')}"`).join(', ');
              const valGroups = rows.map(row => {
                for (const c of cols) {
                  const val = row[c];
                  params.push(val === undefined ? null : val);
                }
                return '(' + cols.map(() => '?').join(', ') + ')';
              }).join(', ');
              sqlText += `(${colList}) VALUES ${valGroups}`;
            }
          }
        } else {
          sqlText += '?';
          params.push(v === undefined ? null : v);
        }
      }
    }
    return { sqlText, params };
  }

  function createSqlHandle(optionsOrUrl, extraOptions) {
    const normalized = normalizeSqlOptions(optionsOrUrl, extraOptions);
    let db = null;
    let closed = false;
    let savepointCounter = 0;
    const ensureDb = () => {
      if (closed) throw new SQLError('SQL connection is closed', 'ERR_SQL_CLOSED');
      if (normalized.adapter !== 'sqlite') {
        throw new SQLError(`Native network driver for adapter "${normalized.adapter}" requires a reachable ${normalized.adapter} server at ${normalized.hostname}:${normalized.port}`, 'ERR_SQL_CONNECT');
      }
      if (!db) {
        if (!sqliteApi || typeof sqliteApi.Database !== 'function') {
          throw new SQLiteError('Native bun:sqlite Database engine is unavailable');
        }
        const dbOpts = {};
        if (normalized.readonly !== undefined) dbOpts.readonly = Boolean(normalized.readonly);
        if (normalized.create !== undefined) dbOpts.create = Boolean(normalized.create);
        db = new sqliteApi.Database(normalized.filename, dbOpts);
      }
      return db;
    };

    function runQuery(sqlText, params, mode, buildLazy) {
      let cancelled = false;
      let currentMode = mode || 'objects';
      let simpleFlag = false;
      let promise = null;
      const execute = () => {
        if (promise) return promise;
        promise = Promise.resolve().then(() => {
          if (cancelled) throw new SQLError('Query cancelled', 'ERR_SQL_CANCELLED');
          if (typeof buildLazy === 'function') {
            const built = buildLazy();
            sqlText = built.sqlText;
            params = built.params;
            buildLazy = null;
          }
          const conn = ensureDb();
          if (simpleFlag) {
            conn.exec(sqlText);
            const empty = [];
            empty.count = 0;
            return empty;
          }
          const stmt = conn.query(sqlText);
          let rows;
          if (currentMode === 'values' || currentMode === 'raw') {
            rows = typeof stmt.values === 'function' ? stmt.values(...params) : stmt.all(...params).map(r => Object.values(r));
            if (currentMode === 'raw') {
              rows = rows.map(r => r.map(v => (v === null || v === undefined ? null : Buffer.from(String(v), 'utf8'))));
            }
          } else {
            rows = stmt.all(...params);
          }
          if (!Array.isArray(rows)) rows = [];
          rows.count = rows.length;
          return rows;
        });
        return promise;
      };
      const q = {
        values() { currentMode = 'values'; return q; },
        raw() { currentMode = 'raw'; return q; },
        simple() { simpleFlag = true; return q; },
        cancel() { cancelled = true; return q; },
        execute() { return execute(); },
        then(onFulfilled, onRejected) { return execute().then(onFulfilled, onRejected); },
        catch(onRejected) { return execute().catch(onRejected); },
        finally(onFinally) { return execute().finally(onFinally); },
      };
      return q;
    }

    function sqlTag(strings, ...values) {
      if (Array.isArray(strings) && Object.prototype.hasOwnProperty.call(strings, 'raw')) {
        return runQuery('', [], 'objects', () => buildParameterizedSql(strings, values));
      }
      // Helper call: sql({ a: 1 }) or sql([1, 2, 3]) or sql(obj, 'col1', 'col2')
      return { [kSqlHelper]: true, kind: 'values', data: strings, cols: values.length > 0 ? values : null };
    }

    sqlTag.options = normalized;
    sqlTag.unsafe = function unsafe(queryText, params = []) {
      return runQuery(String(queryText), Array.isArray(params) ? params : [], 'objects');
    };
    sqlTag.raw = function raw(queryText, params = []) {
      return { [kSqlHelper]: true, kind: 'raw', text: String(queryText), params: Array.isArray(params) ? params : [] };
    };
    sqlTag.begin = async function begin(fnOrOpts, maybeFn) {
      const fn = typeof fnOrOpts === 'function' ? fnOrOpts : maybeFn;
      if (typeof fn !== 'function') throw new TypeError('sql.begin requires a callback function');
      const conn = ensureDb();
      conn.exec('BEGIN');
      const tx = Object.assign(function txTag(strings, ...values) {
        return sqlTag(strings, ...values);
      }, {
        unsafe: sqlTag.unsafe,
        raw: sqlTag.raw,
        savepoint: async function savepoint(spFn) {
          const name = `sp_${++savepointCounter}`;
          conn.exec(`SAVEPOINT ${name}`);
          try {
            const res = await spFn(tx);
            conn.exec(`RELEASE SAVEPOINT ${name}`);
            return res;
          } catch (err) {
            try { conn.exec(`ROLLBACK TO SAVEPOINT ${name}`); } catch {}
            throw err;
          }
        },
      });
      try {
        const res = await fn(tx);
        conn.exec('COMMIT');
        return res;
      } catch (err) {
        try { conn.exec('ROLLBACK'); } catch {}
        throw err;
      }
    };
    sqlTag.reserve = async function reserve() {
      ensureDb();
      let released = false;
      const reserved = Object.assign(function resTag(strings, ...values) {
        if (released) throw new SQLError('Reserved SQL connection already released', 'ERR_SQL_CLOSED');
        return sqlTag(strings, ...values);
      }, {
        unsafe: sqlTag.unsafe,
        raw: sqlTag.raw,
        begin: sqlTag.begin,
        release() { released = true; },
        [Symbol.dispose]() { released = true; },
        async [Symbol.asyncDispose]() { released = true; },
      });
      return reserved;
    };
    sqlTag.close = async function close() {
      if (closed) return;
      closed = true;
      if (db) { try { db.close(); } catch {} db = null; }
    };
    sqlTag.end = sqlTag.close;
    sqlTag[Symbol.asyncDispose] = sqlTag.close;
    return sqlTag;
  }

  function SQL(optionsOrUrl, extraOptions) {
    return createSqlHandle(optionsOrUrl, extraOptions);
  }
  SQL.SQLError = SQLError;
  SQL.SQLiteError = SQLiteError;
  SQL.PostgresError = PostgresError;
  bunApi.SQL = SQL;
  let defaultSqlHandle = null;
  Object.defineProperty(bunApi, 'sql', {
    configurable: true,
    enumerable: true,
    get() {
      if (!defaultSqlHandle) defaultSqlHandle = createSqlHandle(undefined);
      return defaultSqlHandle;
    },
    set(v) {
      Object.defineProperty(bunApi, 'sql', { value: v, writable: true, enumerable: true, configurable: true });
    },
  });
  Object.defineProperty(bunApi, 'postgres', {
    configurable: true,
    enumerable: true,
    get() {
      return bunApi.sql;
    },
    set(v) {
      Object.defineProperty(bunApi, 'postgres', { value: v, writable: true, enumerable: true, configurable: true });
    },
  });

  const macroRegistry = globalThis.__home_macros instanceof Map ? globalThis.__home_macros : new Map();
  if (!(globalThis.__home_macros instanceof Map)) {
    Object.defineProperty(globalThis, '__home_macros', {
      value: macroRegistry,
      writable: false,
      enumerable: false,
      configurable: true,
    });
  }
  bunApi.registerMacro = function registerMacro(id, fn = undefined) {
    if (arguments.length < 2 || typeof id !== 'number') {
      const e = new TypeError('Internal error registering macros: invalid args');
      e.code = 'ERR_INVALID_ARG_TYPE';
      throw e;
    }
    if (typeof fn !== 'function') {
      throw new Error('Macro must be a function');
    }
    const macroId = Math.trunc(id);
    if (!Number.isFinite(macroId) || macroId <= 0) {
      const e = new TypeError('Internal error registering macros: invalid id');
      e.code = 'ERR_INVALID_ARG_TYPE';
      throw e;
    }
    macroRegistry.set(macroId, fn);
  };

  // =========================================================================
  // Native Bun.S3Client / Bun.s3 (#597) — AWS SigV4 HMAC-SHA256 signing,
  // HTTP_PROXY/NO_PROXY resolution, range downloads, presign, and ListObjectsV2
  // =========================================================================
  class S3Error extends Error {
    constructor(message, code = 'ERR_S3_ERROR', path = '', statusCode = 0) {
      super(message);
      this.name = 'S3Error';
      this.code = code;
      if (path) this.path = path;
      if (statusCode) this.statusCode = statusCode;
    }
  }

  function sha256Hex(data) {
    return cryptoApi.createHash('sha256').update(data).digest('hex');
  }
  function hmacSha256(key, data) {
    return cryptoApi.createHmac('sha256', key).update(data).digest();
  }
  function awsUriEncode(str, encodeSlash = true) {
    const bytes = Buffer.from(String(str), 'utf8');
    let out = '';
    for (let i = 0; i < bytes.length; i++) {
      const b = bytes[i];
      const unreserved = (b >= 0x41 && b <= 0x5a) || (b >= 0x61 && b <= 0x7a) ||
        (b >= 0x30 && b <= 0x39) || b === 0x2d || b === 0x2e || b === 0x5f || b === 0x7e;
      if (unreserved || (!encodeSlash && b === 0x2f)) {
        out += String.fromCharCode(b);
      } else {
        out += '%' + b.toString(16).toUpperCase().padStart(2, '0');
      }
    }
    return out;
  }
  function resolveProxyForUrl(targetUrl, explicitProxy) {
    if (explicitProxy !== undefined && explicitProxy !== null) {
      return explicitProxy ? String(explicitProxy) : null;
    }
    const env = (globalThis.process && globalThis.process.env) || {};
    const u = new URL(targetUrl);
    const noProxy = env.NO_PROXY || env.no_proxy || '';
    if (noProxy) {
      const host = u.hostname.toLowerCase();
      const port = u.port || (u.protocol === 'https:' ? '443' : '80');
      for (const rawEntry of noProxy.split(',')) {
        const entry = rawEntry.trim().toLowerCase();
        if (!entry) continue;
        if (entry === '*') return null;
        const [eHost, ePort] = entry.includes(':') ? entry.split(':') : [entry, null];
        if (ePort && ePort !== port) continue;
        const cleanHost = eHost.startsWith('.') ? eHost.slice(1) : eHost;
        if (host === cleanHost || host.endsWith('.' + cleanHost)) return null;
      }
    }
    if (u.protocol === 'https:') return env.HTTPS_PROXY || env.https_proxy || env.ALL_PROXY || env.all_proxy || null;
    return env.HTTP_PROXY || env.http_proxy || env.ALL_PROXY || env.all_proxy || null;
  }
  function signAwsV4(opts) {
    const {
      method, url, region, accessKeyId, secretAccessKey, sessionToken,
      payloadHash, headers = {}, date = new Date(), presignExpires = null,
    } = opts;
    if (!accessKeyId || !secretAccessKey) {
      throw new S3Error('Missing S3 credentials (accessKeyId and secretAccessKey are required)', 'ERR_S3_MISSING_CREDENTIALS');
    }
    const u = new URL(url);
    const pad = (n) => String(n).padStart(2, '0');
    const amzDate = `${date.getUTCFullYear()}${pad(date.getUTCMonth() + 1)}${pad(date.getUTCDate())}T${pad(date.getUTCHours())}${pad(date.getUTCMinutes())}${pad(date.getUTCSeconds())}Z`;
    const dateStamp = amzDate.slice(0, 8);
    const scope = `${dateStamp}/${region}/s3/aws4_request`;
    const canonicalUri = u.pathname.split('/').map(seg => awsUriEncode(decodeURIComponent(seg), true)).join('/') || '/';

    const kDate = hmacSha256(`AWS4${secretAccessKey}`, dateStamp);
    const kRegion = hmacSha256(kDate, region);
    const kService = hmacSha256(kRegion, 's3');
    const kSigning = hmacSha256(kService, 'aws4_request');

    if (presignExpires !== null) {
      const qPairs = [];
      u.searchParams.forEach((v, k) => qPairs.push([k, v]));
      qPairs.push(['X-Amz-Algorithm', 'AWS4-HMAC-SHA256']);
      qPairs.push(['X-Amz-Credential', `${accessKeyId}/${scope}`]);
      qPairs.push(['X-Amz-Date', amzDate]);
      qPairs.push(['X-Amz-Expires', String(presignExpires)]);
      qPairs.push(['X-Amz-SignedHeaders', 'host']);
      if (sessionToken) qPairs.push(['X-Amz-Security-Token', sessionToken]);
      qPairs.sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : (a[1] < b[1] ? -1 : a[1] > b[1] ? 1 : 0)));
      const canonicalQuery = qPairs.map(([k, v]) => `${awsUriEncode(k)}=${awsUriEncode(v)}`).join('&');
      const canonicalHeaders = `host:${u.host}\n`;
      const canonicalReq = `${method}\n${canonicalUri}\n${canonicalQuery}\n${canonicalHeaders}\nhost\nUNSIGNED-PAYLOAD`;
      const stringToSign = `AWS4-HMAC-SHA256\n${amzDate}\n${scope}\n${sha256Hex(canonicalReq)}`;
      const signature = hmacSha256(kSigning, stringToSign).toString('hex');
      const finalPairs = qPairs.concat([['X-Amz-Signature', signature]]);
      finalPairs.sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : (a[1] < b[1] ? -1 : a[1] > b[1] ? 1 : 0)));
      const finalQuery = finalPairs.map(([k, v]) => `${awsUriEncode(k)}=${awsUriEncode(v)}`).join('&');
      return {
        url: `${u.origin}${u.pathname}?${finalQuery}`,
        signature,
        amzDate,
      };
    }

    const qPairs = [];
    u.searchParams.forEach((v, k) => qPairs.push([k, v]));
    qPairs.sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : (a[1] < b[1] ? -1 : a[1] > b[1] ? 1 : 0)));
    const canonicalQuery = qPairs.map(([k, v]) => `${awsUriEncode(k)}=${awsUriEncode(v)}`).join('&');

    const hdrMap = new Map();
    hdrMap.set('host', u.host);
    hdrMap.set('x-amz-content-sha256', payloadHash);
    hdrMap.set('x-amz-date', amzDate);
    if (sessionToken) hdrMap.set('x-amz-security-token', sessionToken);
    for (const [k, v] of Object.entries(headers)) {
      if (v !== undefined && v !== null) hdrMap.set(k.toLowerCase(), String(v).trim());
    }
    const sortedKeys = Array.from(hdrMap.keys()).sort();
    const canonicalHeaders = sortedKeys.map(k => `${k}:${hdrMap.get(k)}\n`).join('');
    const signedHeaders = sortedKeys.join(';');
    const canonicalReq = `${method}\n${canonicalUri}\n${canonicalQuery}\n${canonicalHeaders}\n${signedHeaders}\n${payloadHash}`;
    const stringToSign = `AWS4-HMAC-SHA256\n${amzDate}\n${scope}\n${sha256Hex(canonicalReq)}`;
    const signature = hmacSha256(kSigning, stringToSign).toString('hex');
    const finalHeaders = {};
    for (const [k, v] of hdrMap.entries()) {
      if (k !== 'host') finalHeaders[k] = v;
    }
    finalHeaders.authorization = `AWS4-HMAC-SHA256 Credential=${accessKeyId}/${scope}, SignedHeaders=${signedHeaders}, Signature=${signature}`;
    return { url: u.href, headers: finalHeaders, signature, amzDate };
  }

  function decodeXmlEntities(s) {
    return String(s).replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&apos;/g, "'").replace(/&amp;/g, '&');
  }
  function parseListObjectsXml(xml) {
    const text = String(xml || '');
    if (text.length > 16 * 1024 * 1024) throw new S3Error('ListObjects XML response exceeds size limit', 'ERR_S3_MALFORMED_XML');
    const getTag = (src, tag) => {
      const m = new RegExp(`<${tag}>([\\s\\S]*?)<\\/${tag}>`).exec(src);
      return m ? decodeXmlEntities(m[1]) : undefined;
    };
    const contents = [];
    const blockRe = /<Contents>([\s\S]*?)<\/Contents>/g;
    let m;
    while ((m = blockRe.exec(text)) !== null) {
      const block = m[1];
      const key = getTag(block, 'Key');
      if (key === undefined) continue;
      contents.push({
        key,
        lastModified: getTag(block, 'LastModified'),
        eTag: getTag(block, 'ETag'),
        size: Number(getTag(block, 'Size') || 0),
        storageClass: getTag(block, 'StorageClass'),
      });
    }
    const commonPrefixes = [];
    const cpRe = /<CommonPrefixes>[\s\S]*?<Prefix>([\s\S]*?)<\/Prefix>[\s\S]*?<\/CommonPrefixes>/g;
    while ((m = cpRe.exec(text)) !== null) {
      commonPrefixes.push({ prefix: decodeXmlEntities(m[1]) });
    }
    return {
      name: getTag(text, 'Name'),
      prefix: getTag(text, 'Prefix'),
      isTruncated: getTag(text, 'IsTruncated') === 'true',
      keyCount: Number(getTag(text, 'KeyCount') || contents.length),
      maxKeys: getTag(text, 'MaxKeys') ? Number(getTag(text, 'MaxKeys')) : undefined,
      nextContinuationToken: getTag(text, 'NextContinuationToken'),
      contents,
      commonPrefixes,
    };
  }

  const VALID_S3_STORAGE_CLASSES = new Set([
    'STANDARD', 'DEEP_ARCHIVE', 'EXPRESS_ONEZONE', 'GLACIER', 'GLACIER_IR',
    'INTELLIGENT_TIERING', 'ONEZONE_IA', 'OUTPOSTS', 'REDUCED_REDUNDANCY',
    'SNOW', 'STANDARD_IA',
  ]);
  function validateS3StorageClass(val) {
    if (val === undefined || val === null) return undefined;
    if (typeof val !== 'string' || !VALID_S3_STORAGE_CLASSES.has(val)) {
      throw new TypeError(`Invalid S3 storageClass: ${val}`);
    }
    return val;
  }
  function validateS3HeaderOpts(opts) {
    if (!opts || typeof opts !== 'object') return;
    for (const field of ['contentDisposition', 'contentEncoding', 'acl']) {
      if (opts[field] !== undefined && opts[field] !== null) {
        const s = String(opts[field]);
        if (/[\r\n]/.test(s)) {
          throw new Error(`${field} must not contain newline characters (CR/LF)`);
        }
      }
    }
    if (opts.type !== undefined && opts.type !== null && /[\r\n]/.test(String(opts.type))) {
      throw new Error('type must not contain newline characters (CR/LF)');
    }
  }
  function sanitizeS3Type(rawType) {
    if (rawType === undefined || rawType === null) return undefined;
    const t = String(rawType);
    if (/[\r\n]/.test(t)) {
      throw new Error('type must not contain newline characters (CR/LF)');
    }
    if (/[\x00-\x1f\x7f]/.test(t)) {
      return undefined;
    }
    return t;
  }
  class S3File {
    constructor(client, key, opts = {}) {
      if (typeof key !== 'string' || key.length === 0) {
        throw new S3Error('S3 object key must be a non-empty string', 'ERR_S3_INVALID_PATH');
      }
      const safeOpts = opts && typeof opts === 'object' ? Object.assign({}, opts) : {};
      validateS3StorageClass(safeOpts.storageClass);
      validateS3HeaderOpts(safeOpts);
      const cleanType = sanitizeS3Type(safeOpts.type);
      if (safeOpts.type !== undefined) {
        if (cleanType === undefined) delete safeOpts.type;
        else safeOpts.type = cleanType;
      }
      this._client = client;
      this.name = key.replace(/^\/+/, '');
      this.type = cleanType || 'application/octet-stream';
      this._opts = safeOpts;
      this._offset = safeOpts._offset || 0;
      this._end = safeOpts._end;
    }
    slice(start = 0, end) {
      const s = Math.max(0, Math.trunc(Number(start) || 0));
      const e = end !== undefined ? Math.max(s, Math.trunc(Number(end) || 0)) : undefined;
      return new S3File(this._client, this.name, Object.assign({}, this._opts, { _offset: this._offset + s, _end: e !== undefined ? this._offset + e : this._end }));
    }
    _rangeHeader() {
      if (this._offset > 0 || this._end !== undefined) {
        return this._end !== undefined ? `bytes=${this._offset}-${Math.max(this._offset, this._end - 1)}` : `bytes=${this._offset}-`;
      }
      return null;
    }
    async _getResponse() {
      const hdrs = {};
      const range = this._rangeHeader();
      if (range) hdrs.range = range;
      const resp = await this._client._request('GET', this.name, { headers: hdrs, opts: this._opts });
      if (!resp.ok && resp.status !== 206) {
        let errCode = 'UnknownError';
        let errMsg = `S3 GET ${this.name} failed with status ${resp.status}`;
        try {
          const bodyTxt = await resp.text();
          const cm = /<Code>([^<]+)<\/Code>/.exec(bodyTxt);
          if (cm && cm[1]) errCode = cm[1];
          const mm = /<Message>([^<]+)<\/Message>/.exec(bodyTxt);
          if (mm && mm[1]) errMsg = mm[1];
        } catch {}
        throw new S3Error(errMsg, errCode, this.name, resp.status);
      }
      return resp;
    }
    async bytes() {
      const resp = await this._getResponse();
      const ab = await resp.arrayBuffer();
      return new Uint8Array(ab);
    }
    async arrayBuffer() {
      const resp = await this._getResponse();
      return resp.arrayBuffer();
    }
    async text() {
      const resp = await this._getResponse();
      return resp.text();
    }
    async json() {
      return JSON.parse(await this.text());
    }
    stream() {
      const self = this;
      return new globalThis.ReadableStream({
        async start(c) {
          try {
            const bytes = await self.bytes();
            if (bytes.byteLength > 0) c.enqueue(bytes);
            c.close();
          } catch (err) { c.error(err); }
        },
      });
    }
    write(data, opts) {
      const merged = Object.assign({}, this._opts, opts);
      validateS3StorageClass(merged.storageClass);
      validateS3HeaderOpts(merged);
      return this._client.write(this.name, data, merged);
    }
    writer(writerOpts = {}) {
      const merged = Object.assign({}, this._opts, writerOpts);
      validateS3StorageClass(merged.storageClass);
      validateS3HeaderOpts(merged);
      const self = this;
      const chunks = [];
      let total = 0;
      const partSize = typeof merged.partSize === 'number' && merged.partSize > 0 ? merged.partSize : 5 * 1024 * 1024;
      return {
        write(chunk) {
          const b = typeof chunk === 'string'
            ? Buffer.from(chunk, 'utf8')
            : (Buffer.isBuffer(chunk) ? chunk : (ArrayBuffer.isView(chunk) ? Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength) : Buffer.from(chunk)));
          chunks.push(b);
          total += b.byteLength;
          return b.byteLength;
        },
        flush() { return 0; },
        async end() {
          const full = chunks.length === 1 ? chunks[0] : Buffer.concat(chunks, total);
          if (full.byteLength >= partSize && merged.partSize !== undefined) {
            const initResp = await self._client._request('POST', self.name, { query: { uploads: '' }, opts: merged });
            if (!initResp.ok) throw new S3Error(`S3 InitiateMultipartUpload failed with status ${initResp.status}`, 'ERR_S3_REQUEST_FAILED', self.name, initResp.status);
            const initXml = await initResp.text();
            const mUid = /<UploadId>([^<]+)<\/UploadId>/.exec(initXml);
            const uploadId = mUid ? mUid[1] : '';
            if (!uploadId || /[\s\x00-\x1f\x7f]/.test(uploadId)) {
              throw new S3Error('Failed to initiate multipart upload: invalid UploadId', 'ERR_S3_UPLOAD_FAILED', self.name);
            }
            const etags = [];
            let partNum = 1;
            for (let off = 0; off < full.byteLength; off += partSize) {
              const slice = full.subarray(off, Math.min(full.byteLength, off + partSize));
              const pResp = await self._client._request('PUT', self.name, { body: slice, query: { partNumber: String(partNum), uploadId }, opts: merged });
              if (!pResp.ok) throw new S3Error(`S3 UploadPart failed with status ${pResp.status}`, 'ERR_S3_REQUEST_FAILED', self.name, pResp.status);
              etags.push({ partNum, etag: pResp.headers.get('etag') || `"p${partNum}"` });
              partNum++;
            }
            const completeXml = '<CompleteMultipartUpload>' + etags.map(e => `<Part><PartNumber>${e.partNum}</PartNumber><ETag>${e.etag}</ETag></Part>`).join('') + '</CompleteMultipartUpload>';
            const cResp = await self._client._request('POST', self.name, { body: completeXml, query: { uploadId }, opts: merged });
            if (!cResp.ok) throw new S3Error(`S3 CompleteMultipartUpload failed with status ${cResp.status}`, 'ERR_S3_REQUEST_FAILED', self.name, cResp.status);
            return total;
          }
          return self.write(full, merged);
        },
      };
    }
    async exists() {
      return this._client.exists(this.name, this._opts);
    }
    async stat() {
      return this._client.stat(this.name, this._opts);
    }
    async size() {
      return this._client.size(this.name, this._opts);
    }
    async delete() {
      return this._client.delete(this.name, this._opts);
    }
    unlink() { return this.delete(); }
    presign(opts) {
      return this._client.presign(this.name, Object.assign({}, this._opts, opts));
    }
  }

  class S3Client {
    constructor(options = {}) {
      const opts = options && typeof options === 'object' ? options : {};
      const env = (globalThis.process && globalThis.process.env) || {};
      this.accessKeyId = opts.accessKeyId || env.S3_ACCESS_KEY_ID || env.AWS_ACCESS_KEY_ID || '';
      this.secretAccessKey = opts.secretAccessKey || env.S3_SECRET_ACCESS_KEY || env.AWS_SECRET_ACCESS_KEY || '';
      this.sessionToken = opts.sessionToken || env.S3_SESSION_TOKEN || env.AWS_SESSION_TOKEN || undefined;
      this.region = opts.region || env.S3_REGION || env.AWS_REGION || 'us-east-1';
      this.bucket = opts.bucket || env.S3_BUCKET || env.AWS_BUCKET || '';
      this.endpoint = opts.endpoint || env.S3_ENDPOINT || env.AWS_ENDPOINT || null;
      this.virtualHostedStyle = Boolean(opts.virtualHostedStyle);
      this.proxy = opts.proxy;
      this.requestPayer = Boolean(opts.requestPayer);
      this.storageClass = validateS3StorageClass(opts.storageClass);
      if (opts.queueSize !== undefined) {
        const qs = opts.queueSize;
        if (typeof qs !== 'number' || !Number.isFinite(qs) || qs < 1) {
          throw new RangeError('queueSize must be a number >= 1');
        }
        this.queueSize = Math.min(255, Math.floor(qs));
      }
    }
    static file(key, opts = {}) {
      return new S3Client(opts).file(key, opts);
    }
    static write(key, data, opts = {}) {
      if (typeof key !== 'string' || key.length === 0) {
        throw new TypeError('S3 key must be a non-empty string');
      }
      return new S3Client(opts).write(key, data, opts);
    }
    static presign(key, opts = {}) {
      return new S3Client(opts).presign(key, opts);
    }
    _resolveUrl(key, opts = {}, query = null) {
      const bucket = opts.bucket || this.bucket;
      const region = opts.region || this.region;
      const endpoint = opts.endpoint || this.endpoint;
      const cleanKey = key ? String(key).replace(/^\/+/, '') : '';
      const encodedKey = cleanKey ? cleanKey.split('/').map((seg) => encodeURIComponent(seg)).join('/') : '';
      let base;
      if (endpoint) {
        const ep = String(endpoint).replace(/\/+$/, '');
        if (this.virtualHostedStyle && bucket) {
          const u = new URL(ep);
          u.hostname = `${bucket}.${u.hostname}`;
          base = `${u.origin}/${encodedKey}`;
        } else {
          base = bucket ? `${ep}/${bucket}/${encodedKey}` : `${ep}/${encodedKey}`;
        }
      } else {
        if (!bucket) throw new S3Error('S3 bucket is required when endpoint is not set', 'ERR_S3_MISSING_BUCKET');
        base = `https://${bucket}.s3.${region}.amazonaws.com/${encodedKey}`;
      }
      const u = new URL(base);
      if (query) {
        for (const [k, v] of Object.entries(query)) {
          if (v !== undefined && v !== null) u.searchParams.set(k, String(v));
        }
      }
      return u.href;
    }
    _resolveProxy(signedUrl, opts = {}) {
      return resolveProxyForUrl(signedUrl, opts.proxy !== undefined ? opts.proxy : this.proxy);
    }
    async _request(method, key, { body = null, headers = {}, query = null, opts = {} } = {}) {
      const accessKeyId = opts.accessKeyId || this.accessKeyId;
      const secretAccessKey = opts.secretAccessKey || this.secretAccessKey;
      if (!accessKeyId || !secretAccessKey) {
        throw new S3Error('Missing S3 credentials', 'ERR_S3_MISSING_CREDENTIALS', key);
      }
      const targetUrl = this._resolveUrl(key, opts, query);
      const bodyBuf = body === null || body === undefined
        ? null
        : (typeof body === 'string' ? Buffer.from(body, 'utf8') : (Buffer.isBuffer(body) ? body : Buffer.from(body)));
      const payloadHash = bodyBuf ? sha256Hex(bodyBuf) : sha256Hex('');
      const reqHeaders = Object.assign({}, headers);
      if (opts.requestPayer === true || (opts.requestPayer === undefined && this.requestPayer === true)) {
        reqHeaders['x-amz-request-payer'] = 'requester';
      }
      const scVal = validateS3StorageClass(opts.storageClass !== undefined ? opts.storageClass : this.storageClass);
      if (scVal && (method === 'PUT' || method === 'POST')) {
        reqHeaders['x-amz-storage-class'] = scVal;
      }
      const signed = signAwsV4({
        method,
        url: targetUrl,
        region: opts.region || this.region,
        accessKeyId,
        secretAccessKey,
        sessionToken: opts.sessionToken || this.sessionToken,
        payloadHash,
        headers: reqHeaders,
      });
      const proxy = this._resolveProxy(signed.url, opts);
      const fetchOpts = { method, headers: signed.headers };
      if (bodyBuf !== null) fetchOpts.body = bodyBuf;
      if (proxy) fetchOpts.proxy = proxy;
      return globalThis.fetch(signed.url, fetchOpts);
    }
    file(key, opts) { return new S3File(this, key, opts); }
    write(key, data, opts = {}) {
      validateS3HeaderOpts(opts);
      validateS3StorageClass(opts && opts.storageClass);
      return this._writeAsync(key, data, opts);
    }
    async _writeAsync(key, data, opts = {}) {
      let bodyBuf;
      let inferredType = null;
      if (typeof data === 'string') {
        bodyBuf = Buffer.from(data, 'utf8');
      } else if (Buffer.isBuffer(data)) {
        bodyBuf = data;
      } else if (data && typeof data === 'object' && typeof data.bytes === 'function') {
        if (typeof data.type === 'string' && data.type.length > 0) inferredType = data.type;
        const raw = await data.bytes();
        bodyBuf = Buffer.isBuffer(raw) ? raw : Buffer.from(raw.buffer, raw.byteOffset, raw.byteLength);
      } else if (data && typeof data === 'object' && typeof data.arrayBuffer === 'function') {
        if (typeof data.type === 'string' && data.type.length > 0) inferredType = data.type;
        bodyBuf = Buffer.from(await data.arrayBuffer());
      } else if (ArrayBuffer.isView(data)) {
        bodyBuf = Buffer.from(data.buffer, data.byteOffset, data.byteLength);
      } else if (data instanceof ArrayBuffer) {
        bodyBuf = Buffer.from(data);
      } else {
        bodyBuf = Buffer.from(data);
      }
      const headers = {};
      const validOptType = sanitizeS3Type(opts.type);
      if (validOptType || inferredType) headers['content-type'] = validOptType || inferredType;
      if (opts.acl) headers['x-amz-acl'] = opts.acl;
      if (opts.contentDisposition) headers['content-disposition'] = String(opts.contentDisposition);
      if (opts.contentEncoding) headers['content-encoding'] = String(opts.contentEncoding);
      const resp = await this._request('PUT', key, { body: bodyBuf, headers, opts });
      if (!resp.ok) throw new S3Error(`S3 PUT ${key} failed with status ${resp.status}`, 'ERR_S3_REQUEST_FAILED', key, resp.status);
      return bodyBuf.byteLength;
    }
    async size(key, opts = {}) {
      const info = await this.stat(key, opts);
      return info.size;
    }
    async exists(key, opts = {}) {
      const resp = await this._request('HEAD', key, { opts });
      if (resp.status === 404) return false;
      if (resp.ok) return true;
      throw new S3Error(`S3 HEAD ${key} failed with status ${resp.status}`, 'ERR_S3_REQUEST_FAILED', key, resp.status);
    }
    async stat(key, opts = {}) {
      const resp = await this._request('HEAD', key, { opts });
      if (!resp.ok) throw new S3Error(`S3 HEAD ${key} failed with status ${resp.status}`, 'ERR_S3_REQUEST_FAILED', key, resp.status);
      const lm = resp.headers.get('last-modified');
      return {
        size: Number(resp.headers.get('content-length') || 0),
        etag: resp.headers.get('etag') || '',
        lastModified: lm ? new Date(lm) : new Date(0),
        type: resp.headers.get('content-type') || 'application/octet-stream',
      };
    }
    async delete(key, opts = {}) {
      const resp = await this._request('DELETE', key, { opts });
      if (!resp.ok && resp.status !== 204 && resp.status !== 404) {
        throw new S3Error(`S3 DELETE ${key} failed with status ${resp.status}`, 'ERR_S3_REQUEST_FAILED', key, resp.status);
      }
    }
    unlink(key, opts) { return this.delete(key, opts); }
    async list(input = {}, opts = {}) {
      const query = { 'list-type': '2' };
      if (input.prefix !== undefined) query.prefix = input.prefix;
      if (input.delimiter !== undefined) query.delimiter = input.delimiter;
      if (input.maxKeys !== undefined) query['max-keys'] = input.maxKeys;
      if (input.continuationToken !== undefined) query['continuation-token'] = input.continuationToken;
      if (input.startAfter !== undefined) query['start-after'] = input.startAfter;
      const resp = await this._request('GET', '', { query, opts });
      if (!resp.ok) throw new S3Error(`S3 ListObjectsV2 failed with status ${resp.status}`, 'ERR_S3_REQUEST_FAILED', '', resp.status);
      return parseListObjectsXml(await resp.text());
    }
    presign(key, opts = {}) {
      const method = (opts.method || 'GET').toUpperCase();
      const expiresIn = opts.expiresIn !== undefined ? Number(opts.expiresIn) : 86400;
      if (!Number.isFinite(expiresIn) || expiresIn < 1 || expiresIn > 604800) {
        throw new S3Error('S3 presign expiresIn must be between 1 and 604800 seconds', 'ERR_S3_INVALID_EXPIRES');
      }
      const presignQuery = {};
      if (opts.requestPayer === true || (opts.requestPayer === undefined && this.requestPayer === true)) {
        presignQuery['x-amz-request-payer'] = 'requester';
      }
      const scPresign = validateS3StorageClass(opts.storageClass !== undefined ? opts.storageClass : this.storageClass);
      if (scPresign) {
        presignQuery['x-amz-storage-class'] = scPresign;
      }
      if (opts.acl) {
        presignQuery['X-Amz-Acl'] = String(opts.acl);
      }
      const targetUrl = this._resolveUrl(key, opts, Object.keys(presignQuery).length > 0 ? presignQuery : null);
      return signAwsV4({
        method,
        url: targetUrl,
        region: opts.region || this.region,
        accessKeyId: opts.accessKeyId || this.accessKeyId,
        secretAccessKey: opts.secretAccessKey || this.secretAccessKey,
        sessionToken: opts.sessionToken || this.sessionToken,
        presignExpires: Math.floor(expiresIn),
      }).url;
    }
  }
  S3Client.S3Error = S3Error;
  bunApi.S3Client = S3Client;
  bunApi.S3Error = S3Error;
  let defaultS3Client = null;
  Object.defineProperty(bunApi, 's3', {
    configurable: true,
    enumerable: true,
    get() {
      if (!defaultS3Client) defaultS3Client = new S3Client();
      return defaultS3Client;
    },
  });

  // =========================================================================
  // Native Bun.Image (#593) — real binary image header inspection, PNG codec
  // (using native Zig zlib deflate/inflate + IEEE CRC32), resize, crop, flip
  // =========================================================================
  function crc32Bytes(buf, start = 0, end = buf.length) {
    return bunHash.crc32(buf.subarray(start, end));
  }
  function paethPredictor(a, b, c) {
    const p = a + b - c;
    const pa = Math.abs(p - a), pb = Math.abs(p - b), pc = Math.abs(p - c);
    if (pa <= pb && pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
  }
  function inspectImageBuffer(bytes) {
    const b = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
    if (b.length >= 24 && b[0] === 0x89 && b[1] === 0x50 && b[2] === 0x4e && b[3] === 0x47 &&
        b[4] === 0x0d && b[5] === 0x0a && b[6] === 0x1a && b[7] === 0x0a) {
      const dv = new DataView(b.buffer, b.byteOffset, b.byteLength);
      const width = dv.getUint32(16, false);
      const height = dv.getUint32(20, false);
      const bitDepth = b[24];
      const colorType = b[25];
      const channels = colorType === 6 ? 4 : colorType === 2 ? 3 : colorType === 4 ? 2 : 1;
      return { format: 'png', width, height, bitDepth, channels, hasAlpha: colorType === 4 || colorType === 6 };
    }
    if (b.length >= 10 && b[0] === 0x47 && b[1] === 0x49 && b[2] === 0x46 && b[3] === 0x38) {
      const dv = new DataView(b.buffer, b.byteOffset, b.byteLength);
      return { format: 'gif', width: dv.getUint16(6, true), height: dv.getUint16(8, true), channels: 4, hasAlpha: true };
    }
    if (b.length >= 26 && b[0] === 0x42 && b[1] === 0x4d) {
      const dv = new DataView(b.buffer, b.byteOffset, b.byteLength);
      return { format: 'bmp', width: dv.getInt32(18, true), height: Math.abs(dv.getInt32(22, true)), channels: 3, hasAlpha: false };
    }
    if (b.length >= 30 && b[0] === 0x52 && b[1] === 0x49 && b[2] === 0x46 && b[3] === 0x46 &&
        b[8] === 0x57 && b[9] === 0x45 && b[10] === 0x42 && b[11] === 0x50) {
      const tag = String.fromCharCode(b[12], b[13], b[14], b[15]);
      const dv = new DataView(b.buffer, b.byteOffset, b.byteLength);
      if (tag === 'VP8X') {
        const w = 1 + (b[24] | (b[25] << 8) | (b[26] << 16));
        const h = 1 + (b[27] | (b[28] << 8) | (b[29] << 16));
        return { format: 'webp', width: w, height: h, channels: (b[20] & 0x10) ? 4 : 3, hasAlpha: Boolean(b[20] & 0x10) };
      }
      if (tag === 'VP8 ' && b.length >= 30) {
        return { format: 'webp', width: dv.getUint16(26, true) & 0x3fff, height: dv.getUint16(28, true) & 0x3fff, channels: 3, hasAlpha: false };
      }
      if (tag === 'VP8L' && b.length >= 25) {
        const bits = dv.getUint32(21, true);
        return { format: 'webp', width: (bits & 0x3fff) + 1, height: ((bits >>> 14) & 0x3fff) + 1, channels: 4, hasAlpha: true };
      }
    }
    if (b.length >= 4 && b[0] === 0xff && b[1] === 0xd8) {
      let off = 2;
      while (off + 8 < b.length) {
        if (b[off] !== 0xff) break;
        const marker = b[off + 1];
        const segLen = (b[off + 2] << 8) | b[off + 3];
        if (marker === 0xc0 || marker === 0xc1 || marker === 0xc2) {
          const height = (b[off + 5] << 8) | b[off + 6];
          const width = (b[off + 7] << 8) | b[off + 8];
          const channels = b[off + 9] || 3;
          return { format: 'jpeg', width, height, channels, hasAlpha: false };
        }
        if (segLen < 2) break;
        off += 2 + segLen;
      }
    }
    throw new Error('Unsupported or malformed image data');
  }
  function encodePngRgba(rgba, width, height) {
    const stride = width * 4;
    const raw = Buffer.alloc((stride + 1) * height);
    for (let y = 0; y < height; y++) {
      raw[y * (stride + 1)] = 0; // Filter type 0 (None)
      raw.set(rgba.subarray(y * stride, (y + 1) * stride), y * (stride + 1) + 1);
    }
    const idatData = zlibApi.deflateSync(raw);
    const makeChunk = (typeStr, data) => {
      const len = data.length;
      const chunk = Buffer.alloc(12 + len);
      chunk.writeUInt32BE(len, 0);
      chunk.write(typeStr, 4, 4, 'ascii');
      if (len > 0) chunk.set(data, 8);
      chunk.writeUInt32BE(crc32Bytes(chunk, 4, 8 + len), 8 + len);
      return chunk;
    };
    const ihdr = Buffer.alloc(13);
    ihdr.writeUInt32BE(width, 0);
    ihdr.writeUInt32BE(height, 4);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // RGBA
    ihdr[10] = 0; ihdr[11] = 0; ihdr[12] = 0;
    const sig = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    return Buffer.concat([sig, makeChunk('IHDR', ihdr), makeChunk('IDAT', idatData), makeChunk('IEND', Buffer.alloc(0))]);
  }
  function decodePngToRgba(bytes) {
    const b = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
    const info = inspectImageBuffer(b);
    if (info.format !== 'png') throw new Error(`PNG decode expected PNG input, got ${info.format}`);
    const dv = new DataView(b.buffer, b.byteOffset, b.byteLength);
    let pos = 8;
    const idatChunks = [];
    let colorType = 6;
    while (pos + 12 <= b.length) {
      const len = dv.getUint32(pos, false);
      const type = String.fromCharCode(b[pos + 4], b[pos + 5], b[pos + 6], b[pos + 7]);
      if (pos + 12 + len > b.length) throw new Error('Truncated PNG chunk');
      const expectedCrc = dv.getUint32(pos + 8 + len, false);
      const actualCrc = crc32Bytes(b, pos + 4, pos + 8 + len);
      if (expectedCrc !== actualCrc) throw new Error(`PNG CRC mismatch in chunk ${type}`);
      if (type === 'IHDR') colorType = b[pos + 8 + 9];
      else if (type === 'IDAT') idatChunks.push(Buffer.from(b.subarray(pos + 8, pos + 8 + len)));
      else if (type === 'IEND') break;
      pos += 12 + len;
    }
    const bpp = colorType === 6 ? 4 : colorType === 2 ? 3 : colorType === 4 ? 2 : 1;
    const raw = zlibApi.inflateSync(Buffer.concat(idatChunks));
    const stride = info.width * bpp;
    const recon = new Uint8Array(info.height * stride);
    for (let y = 0; y < info.height; y++) {
      const filter = raw[y * (stride + 1)];
      const rowIn = y * (stride + 1) + 1;
      const rowOut = y * stride;
      for (let x = 0; x < stride; x++) {
        const val = raw[rowIn + x];
        const left = x >= bpp ? recon[rowOut + x - bpp] : 0;
        const up = y > 0 ? recon[rowOut - stride + x] : 0;
        const upLeft = (x >= bpp && y > 0) ? recon[rowOut - stride + x - bpp] : 0;
        let outByte;
        if (filter === 0) outByte = val;
        else if (filter === 1) outByte = (val + left) & 0xff;
        else if (filter === 2) outByte = (val + up) & 0xff;
        else if (filter === 3) outByte = (val + ((left + up) >>> 1)) & 0xff;
        else if (filter === 4) outByte = (val + paethPredictor(left, up, upLeft)) & 0xff;
        else throw new Error(`Invalid PNG filter type: ${filter}`);
        recon[rowOut + x] = outByte;
      }
    }
    if (bpp === 4) return { width: info.width, height: info.height, rgba: recon };
    const rgba = new Uint8Array(info.width * info.height * 4);
    for (let i = 0, p = 0; i < info.width * info.height; i++, p += 4) {
      if (bpp === 3) { rgba[p] = recon[i * 3]; rgba[p + 1] = recon[i * 3 + 1]; rgba[p + 2] = recon[i * 3 + 2]; rgba[p + 3] = 255; }
      else if (bpp === 2) { rgba[p] = rgba[p + 1] = rgba[p + 2] = recon[i * 2]; rgba[p + 3] = recon[i * 2 + 1]; }
      else { rgba[p] = rgba[p + 1] = rgba[p + 2] = recon[i]; rgba[p + 3] = 255; }
    }
    return { width: info.width, height: info.height, rgba };
  }

  class BunImage {
    constructor(input, rawOpts) {
      if (rawOpts && rawOpts.raw) {
        const { width, height, channels = 4 } = rawOpts.raw;
        if (!Number.isInteger(width) || !Number.isInteger(height) || width <= 0 || height <= 0) {
          throw new RangeError('Invalid image dimensions');
        }
        const src = input instanceof Uint8Array ? input : new Uint8Array(input);
        const rgba = new Uint8Array(width * height * 4);
        if (channels === 4) rgba.set(src.subarray(0, rgba.length));
        else if (channels === 3) {
          for (let i = 0; i < width * height; i++) {
            rgba[i * 4] = src[i * 3]; rgba[i * 4 + 1] = src[i * 3 + 1]; rgba[i * 4 + 2] = src[i * 3 + 2]; rgba[i * 4 + 3] = 255;
          }
        }
        this._width = width; this._height = height; this._rgba = rgba; this._format = 'raw';
        this._source = null;
      } else {
        const bytes = input instanceof ArrayBuffer ? new Uint8Array(input) : new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
        const info = inspectImageBuffer(bytes);
        this._width = info.width;
        this._height = info.height;
        this._format = info.format;
        this._info = info;
        this._source = bytes;
        this._rgba = null;
      }
    }
    get width() { return this._width; }
    get height() { return this._height; }
    get format() { return this._format; }
    _ensureRgba() {
      if (!this._rgba) {
        const dec = decodePngToRgba(this._source);
        this._width = dec.width; this._height = dec.height; this._rgba = dec.rgba;
      }
      return this._rgba;
    }
    resize(newWidth, newHeight) {
      const w = Math.max(1, Math.round(Number(newWidth)));
      const h = Math.max(1, Math.round(Number(newHeight || Math.round(this._height * (w / this._width)))));
      const src = this._ensureRgba();
      const dst = new Uint8Array(w * h * 4);
      for (let y = 0; y < h; y++) {
        const sy = Math.min(this._height - 1, Math.floor((y * this._height) / h));
        for (let x = 0; x < w; x++) {
          const sx = Math.min(this._width - 1, Math.floor((x * this._width) / w));
          const sp = (sy * this._width + sx) * 4;
          const dp = (y * w + x) * 4;
          dst[dp] = src[sp]; dst[dp + 1] = src[sp + 1]; dst[dp + 2] = src[sp + 2]; dst[dp + 3] = src[sp + 3];
        }
      }
      this._width = w; this._height = h; this._rgba = dst;
      return this;
    }
    crop({ left = 0, top = 0, width, height }) {
      const src = this._ensureRgba();
      if (left < 0 || top < 0 || width <= 0 || height <= 0 || left + width > this._width || top + height > this._height) {
        throw new RangeError('Crop region exceeds image bounds');
      }
      const dst = new Uint8Array(width * height * 4);
      for (let y = 0; y < height; y++) {
        const srcOff = ((top + y) * this._width + left) * 4;
        dst.set(src.subarray(srcOff, srcOff + width * 4), y * width * 4);
      }
      this._width = width; this._height = height; this._rgba = dst;
      return this;
    }
    flip() {
      const src = this._ensureRgba();
      const stride = this._width * 4;
      const dst = new Uint8Array(src.length);
      for (let y = 0; y < this._height; y++) {
        dst.set(src.subarray((this._height - 1 - y) * stride, (this._height - y) * stride), y * stride);
      }
      this._rgba = dst;
      return this;
    }
    toRaw() { return Buffer.from(this._ensureRgba()); }
    toBuffer(opts = {}) {
      const fmt = (opts.format || 'png').toLowerCase();
      if (fmt === 'png') return encodePngRgba(this._ensureRgba(), this._width, this._height);
      if (fmt === 'raw') return this.toRaw();
      throw new Error(`Unsupported output image format: ${fmt}`);
    }
    static info(bytes) { return inspectImageBuffer(bytes); }
    static decode(bytes) { return new BunImage(bytes); }
  }
  bunApi.Image = BunImage;

  if (typeof nativePasswordHash === 'function' && typeof nativePasswordVerify === 'function') {
    function pwTypeErr(message) {
      const err = new TypeError(message);
      err.code = 'ERR_INVALID_ARG_TYPE';
      return err;
    }
    function pwVerifyErr(code, tag) {
      const err = new Error(`Password verification failed with error "${tag}"`);
      err.code = code;
      return err;
    }
    function encodePwBytes(input, label, fnName) {
      if (typeof input === 'string') return new Uint8Array(Buffer.from(input, 'utf8'));
      if (input instanceof ArrayBuffer) return new Uint8Array(input);
      if (ArrayBuffer.isView(input)) return new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
      throw pwTypeErr(`Expected ${label} to be a string or TypedArray for '${fnName}'.`);
    }
    function parsePasswordAlgoName(name) {
      if (name === 'argon2i') return 0;
      if (name === 'argon2d') return 1;
      if (name === 'argon2id') return 2;
      if (name === 'bcrypt') return 3;
      throw pwTypeErr(`Algorithm '${name}' is not supported. Supported: argon2id, argon2d, argon2i, bcrypt`);
    }
    function parsePasswordOpts(algorithmOrOpts) {
      if (algorithmOrOpts === undefined || algorithmOrOpts === null) {
        return { algoId: 2, p1: 2, p2: 65536 }; // default argon2id
      }
      if (typeof algorithmOrOpts === 'string') {
        const algoId = parsePasswordAlgoName(algorithmOrOpts);
        return algoId === 3 ? { algoId: 3, p1: 10, p2: 0 } : { algoId, p1: 2, p2: 65536 };
      }
      if (typeof algorithmOrOpts !== 'object') {
        throw pwTypeErr("Expected options to be a string or an object for 'hash'.");
      }
      if (typeof algorithmOrOpts.algorithm !== 'string') {
        throw pwTypeErr("Expected options.algorithm to be a string for 'hash'.");
      }
      const algoId = parsePasswordAlgoName(algorithmOrOpts.algorithm);
      if (algoId === 3) {
        const cost = algorithmOrOpts.cost !== undefined ? algorithmOrOpts.cost : 10;
        if (typeof cost !== 'number' || !Number.isInteger(cost) || cost < 4 || cost > 31) {
          throw pwTypeErr('Rounds must be an integer between 4 and 31');
        }
        return { algoId: 3, p1: cost, p2: 0 };
      }
      const timeCost = algorithmOrOpts.timeCost !== undefined ? algorithmOrOpts.timeCost : 2;
      const memoryCost = algorithmOrOpts.memoryCost !== undefined ? algorithmOrOpts.memoryCost : 65536;
      if (typeof timeCost !== 'number' || !Number.isInteger(timeCost) || timeCost < 1 || timeCost > 65536) {
        throw new RangeError('Time cost must be between 1 and 65536');
      }
      if (typeof memoryCost !== 'number' || !Number.isInteger(memoryCost) || memoryCost < 8) {
        throw new RangeError('Memory cost must be at least 8');
      }
      if (memoryCost > 4194304) {
        throw new RangeError('Memory cost must be at most 4194304');
      }
      return { algoId, p1: timeCost, p2: memoryCost };
    }
    function validateVerifyAlgorithm(algorithm) {
      if (algorithm === undefined || algorithm === null) return null;
      if (typeof algorithm !== 'string') {
        throw pwTypeErr("Expected algorithm to be a string for 'verify'.");
      }
      parsePasswordAlgoName(algorithm);
      return algorithm;
    }
    function runVerifyNative(pwBytes, hashBytes, explicitAlgo) {
      if (pwBytes.byteLength === 0 || hashBytes.byteLength === 0) return false;
      if (explicitAlgo !== null) {
        const hStr = Buffer.from(hashBytes).toString('utf8');
        if (explicitAlgo === 'bcrypt') {
          if (hStr.startsWith('$argon2')) return false;
          if (!hStr.startsWith('$2')) throw pwVerifyErr('PASSWORD_INVALID_ENCODING', 'InvalidEncoding');
        } else {
          if (!hStr.startsWith('$argon2')) throw pwVerifyErr('PASSWORD_INVALID_ENCODING', 'InvalidEncoding');
        }
      }
      const rc = nativePasswordVerify(pwBytes, hashBytes);
      if (rc === 1) return true;
      if (rc === 0) return false;
      if (rc === -2) throw pwVerifyErr('PASSWORD_WEAK_PARAMETERS', 'WeakParameters');
      if (rc === -3) throw pwVerifyErr('PASSWORD_INVALID_ENCODING', 'InvalidEncoding');
      throw pwVerifyErr('PASSWORD_UNSUPPORTED_ALGORITHM', 'UnsupportedAlgorithm');
    }
    const passwordApi = {
      hashSync(password, algorithm) {
        if (arguments.length < 1) throw pwTypeErr('password is required');
        const pwBytes = encodePwBytes(password, 'password', 'hash');
        if (pwBytes.byteLength === 0) throw pwTypeErr('password must not be empty');
        const { algoId, p1, p2 } = parsePasswordOpts(algorithm);
        const res = nativePasswordHash(pwBytes, algoId, p1, p2);
        if (typeof res !== 'string') throw new Error('Password hashing failed');
        return res;
      },
      verifySync(password, hash, algorithm) {
        if (arguments.length < 2) throw pwTypeErr('password and hash are required');
        const explicitAlgo = validateVerifyAlgorithm(algorithm);
        const pwBytes = encodePwBytes(password, 'password', 'verify');
        const hashBytes = encodePwBytes(hash, 'hash', 'verify');
        return runVerifyNative(pwBytes, hashBytes, explicitAlgo);
      },
      hash(password, algorithm) {
        if (arguments.length < 1) throw pwTypeErr('password is required');
        const pwBytes = encodePwBytes(password, 'password', 'hash');
        if (pwBytes.byteLength === 0) throw pwTypeErr('password must not be empty');
        const { algoId, p1, p2 } = parsePasswordOpts(algorithm);
        return Promise.resolve().then(() => {
          const res = nativePasswordHash(pwBytes, algoId, p1, p2);
          if (typeof res !== 'string') throw new Error('Password hashing failed');
          return res;
        });
      },
      verify(password, hash, algorithm) {
        if (arguments.length < 2) throw pwTypeErr('password and hash are required');
        const explicitAlgo = validateVerifyAlgorithm(algorithm);
        const pwBytes = encodePwBytes(password, 'password', 'verify');
        const hashBytes = encodePwBytes(hash, 'hash', 'verify');
        return Promise.resolve().then(() => runVerifyNative(pwBytes, hashBytes, explicitAlgo));
      },
    };
    bunApi.password = passwordApi;
  }

  // ---- Bun.resolveSync & Bun.resolve ----
  if (typeof bunApi.resolveSync !== 'function') {
    bunApi.resolveSync = function resolveSync(specifier, root) {
      if (globalThis.Home && typeof globalThis.Home.resolveSync === 'function') {
        return globalThis.Home.resolveSync(specifier, root);
      }
      throw new Error(`Cannot resolve "${String(specifier)}"`);
    };
  }
  if (typeof bunApi.resolve !== 'function') {
    bunApi.resolve = function resolve(specifier, root) {
      return Promise.resolve().then(() => bunApi.resolveSync(specifier, root));
    };
  }

  // ---- Bun.YAML.stringify (YAML 1.2 block & flow serializer matching Bun) ----
  if (bunApi.YAML && typeof bunApi.YAML.stringify !== 'function') {
    const YAML_RESERVED = /^(?:true|false|null|~|yes|no|on|off|y|n|\+?\.inf|-\.inf|\.nan)$/i;
    const YAML_NUMERIC = /^[+-]?(?:0x[0-9a-fA-F_]+|0o[0-7_]+|0b[01_]+|(?:\d[\d_]*)(?:\.[\d_]*)?(?:[eE][+-]?\d+)?|\.\d[\d_]*(?:[eE][+-]?\d+)?)$/;
    const YAML_START_SPECIAL = /^[-?:,\[\]{}#&*!|>'"%@`]/;

    function yamlNeedsQuotes(str, flow) {
      if (str.length === 0) return true;
      if (str.trim() !== str) return true;
      if (/[\x00-\x1f\x7f\u0085\u2028\u2029\\"]/.test(str)) return true;
      if (YAML_RESERVED.test(str) || YAML_NUMERIC.test(str)) return true;
      if (YAML_START_SPECIAL.test(str)) return true;
      if (str.includes(': ') || str.includes(' #') || str.endsWith(':')) return true;
      if (flow && /[,[\]{}]/.test(str)) return true;
      return false;
    }

    function yamlFormatString(str, flow) {
      return yamlNeedsQuotes(str, flow) ? JSON.stringify(str) : str;
    }

    function yamlFormatKey(key, flow) {
      return yamlNeedsQuotes(key, flow) ? JSON.stringify(key) : key;
    }

    function yamlIsOmitted(v) {
      return v === undefined || typeof v === 'function' || typeof v === 'symbol';
    }

    function yamlApplyReplacer(holder, key, val, replacerFn) {
      if (val && typeof val === 'object' && typeof val.toJSON === 'function') {
        val = val.toJSON(key);
      }
      if (replacerFn) {
        val = replacerFn.call(holder, key, val);
      }
      return val;
    }

    bunApi.YAML.stringify = function stringify(value, replacer, space) {
      let indentUnit = '';
      if (typeof space === 'number' && Number.isFinite(space) && space > 0) {
        indentUnit = ' '.repeat(Math.min(10, Math.floor(space)));
      } else if (typeof space === 'string' && space.length > 0) {
        indentUnit = space.slice(0, 10);
      }
      const replacerFn = typeof replacer === 'function' ? replacer : null;
      const allowKeys = Array.isArray(replacer) ? replacer.map(k => String(k)) : null;
      const seen = new Set();

      const rootHolder = { '': value };
      const rootVal = yamlApplyReplacer(rootHolder, '', value, replacerFn);
      if (yamlIsOmitted(rootVal)) return undefined;

      function formatScalar(v, flow) {
        if (v === null) return 'null';
        const t = typeof v;
        if (t === 'boolean') return v ? 'true' : 'false';
        if (t === 'number') {
          if (Number.isNaN(v)) return '.nan';
          if (v === Infinity) return '.inf';
          if (v === -Infinity) return '-.inf';
          return Object.is(v, -0) ? '0' : String(v);
        }
        if (t === 'bigint') return String(v);
        if (t === 'string') return yamlFormatString(v, flow);
        return 'null';
      }

      function serializeFlow(v) {
        if (v === null || typeof v !== 'object') return formatScalar(v, true);
        if (seen.has(v)) throw new TypeError('Converting circular structure to YAML');
        seen.add(v);
        try {
          if (Array.isArray(v)) {
            if (v.length === 0) return '[]';
            const items = [];
            for (let i = 0; i < v.length; i++) {
              const item = yamlApplyReplacer(v, String(i), v[i], replacerFn);
              items.push(yamlIsOmitted(item) ? 'null' : serializeFlow(item));
            }
            return '[' + items.join(',') + ']';
          }
          const keys = allowKeys ? allowKeys.filter(k => Object.prototype.hasOwnProperty.call(v, k)) : Object.keys(v);
          const pairs = [];
          for (let i = 0; i < keys.length; i++) {
            const k = keys[i];
            const prop = yamlApplyReplacer(v, k, v[k], replacerFn);
            if (yamlIsOmitted(prop)) continue;
            pairs.push(`${yamlFormatKey(k, true)}: ${serializeFlow(prop)}`);
          }
          return '{' + pairs.join(',') + '}';
        } finally {
          seen.delete(v);
        }
      }

      function isInlineBlock(v) {
        if (v === null || typeof v !== 'object') return true;
        if (Array.isArray(v)) return v.length === 0;
        const keys = allowKeys ? allowKeys.filter(k => Object.prototype.hasOwnProperty.call(v, k)) : Object.keys(v);
        for (let i = 0; i < keys.length; i++) {
          const prop = yamlApplyReplacer(v, keys[i], v[keys[i]], replacerFn);
          if (!yamlIsOmitted(prop)) return false;
        }
        return true;
      }

      function serializeBlock(v, prefix) {
        if (v === null || typeof v !== 'object') return formatScalar(v, false);
        if (seen.has(v)) throw new TypeError('Converting circular structure to YAML');
        seen.add(v);
        try {
          if (Array.isArray(v)) {
            if (v.length === 0) return '[]';
            const lines = [];
            const dashIndent = ' '.repeat(Math.max(2, indentUnit.length));
            for (let i = 0; i < v.length; i++) {
              const item = yamlApplyReplacer(v, String(i), v[i], replacerFn);
              if (yamlIsOmitted(item)) {
                lines.push(`${prefix}- null`);
              } else if (isInlineBlock(item)) {
                lines.push(`${prefix}- ${serializeBlock(item, prefix + dashIndent)}`);
              } else {
                const sub = serializeBlock(item, prefix + dashIndent);
                const stripped = sub.startsWith(prefix + dashIndent) ? sub.slice((prefix + dashIndent).length) : sub;
                lines.push(`${prefix}- ${stripped}`);
              }
            }
            return lines.join('\n');
          }
          const keys = allowKeys ? allowKeys.filter(k => Object.prototype.hasOwnProperty.call(v, k)) : Object.keys(v);
          const entries = [];
          for (let i = 0; i < keys.length; i++) {
            const k = keys[i];
            const prop = yamlApplyReplacer(v, k, v[k], replacerFn);
            if (!yamlIsOmitted(prop)) entries.push([k, prop]);
          }
          if (entries.length === 0) return '{}';
          const lines = [];
          for (let i = 0; i < entries.length; i++) {
            const [k, prop] = entries[i];
            const kStr = yamlFormatKey(k, false);
            if (isInlineBlock(prop)) {
              lines.push(`${prefix}${kStr}: ${serializeBlock(prop, prefix + indentUnit)}`);
            } else {
              lines.push(`${prefix}${kStr}:\n${serializeBlock(prop, prefix + indentUnit)}`);
            }
          }
          return lines.join('\n');
        } finally {
          seen.delete(v);
        }
      }

      return indentUnit.length > 0 ? serializeBlock(rootVal, '') : serializeFlow(rootVal);
    };
  }

  // ---- #1154 Wave 2: Bun.color, deepMatch, randomUUIDv5, sha, sliceAnsi, wrapAnsi, readableStreamTo*, metadata ----
  if (!('cwd' in bunApi)) {
    Object.defineProperty(bunApi, 'cwd', {
      get() { return typeof process !== 'undefined' && typeof process.cwd === 'function' ? process.cwd() : '/'; },
      enumerable: true,
      configurable: true,
    });
  }
  if (!('origin' in bunApi)) bunApi.origin = '';
  if (!('isStandaloneExecutable' in bunApi)) bunApi.isStandaloneExecutable = false;
  if (!('version_with_sha' in bunApi)) bunApi.version_with_sha = `${bunApi.version} (${bunApi.revision})`;
  if (!('enableANSIColors' in bunApi)) {
    const noColor = typeof process !== 'undefined' && process.env && ('NO_COLOR' in process.env && process.env.NO_COLOR !== '');
    const forceColor = typeof process !== 'undefined' && process.env && ('FORCE_COLOR' in process.env && process.env.FORCE_COLOR !== '0');
    bunApi.enableANSIColors = forceColor ? true : !noColor;
  }
  if (typeof bunApi.fetch !== 'function') {
    bunApi.fetch = function bunFetch(input, init) {
      if (typeof globalThis.fetch !== 'function') {
        throw new TypeError('globalThis.fetch is not available');
      }
      return globalThis.fetch(input, init);
    };
  }
  if (typeof bunApi.sha !== 'function') {
    bunApi.sha = function sha(data, encoding) {
      return bunApi.SHA512_256.hash(data, encoding);
    };
  }

  // Bun.deepMatch(subset, object)
  bunApi.deepMatch = function deepMatch(subset, object) {
    if (Object.is(subset, object)) return true;
    if (subset === null || object === null || typeof subset !== 'object' || typeof object !== 'object') return false;
    if (subset instanceof Date && object instanceof Date) return Object.is(subset.getTime(), object.getTime());
    if (subset instanceof RegExp && object instanceof RegExp) return subset.source === object.source && subset.flags === object.flags;
    if (Array.isArray(subset)) {
      if (!Array.isArray(object) || subset.length !== object.length) return false;
      for (let i = 0; i < subset.length; i++) if (!bunApi.deepMatch(subset[i], object[i])) return false;
      return true;
    }
    if (subset instanceof Map) {
      if (!(object instanceof Map)) return false;
      for (const [k, v] of subset.entries()) {
        if (!object.has(k) || !bunApi.deepMatch(v, object.get(k))) return false;
      }
      return true;
    }
    if (subset instanceof Set) {
      if (!(object instanceof Set)) return false;
      for (const v of subset.values()) { if (!object.has(v)) return false; }
      return true;
    }
    for (const k of Object.keys(subset)) {
      if (!(k in object)) return false;
      if (!bunApi.deepMatch(subset[k], object[k])) return false;
    }
    return true;
  };

  // Bun.randomUUIDv5(name, namespace, encoding)
  const UUIDV5_NAMESPACES = {
    dns: '6ba7b810-9dad-11d1-80b4-00c04fd430c8',
    url: '6ba7b811-9dad-11d1-80b4-00c04fd430c8',
    oid: '6ba7b812-9dad-11d1-80b4-00c04fd430c8',
    x500: '6ba7b814-9dad-11d1-80b4-00c04fd430c8',
  };
  function parseUuidBytes(ns) {
    if (ns instanceof Uint8Array) {
      if (ns.byteLength !== 16) throw new TypeError('UUID namespace buffer must be 16 bytes');
      return ns;
    }
    if (ArrayBuffer.isView(ns)) {
      const u = new Uint8Array(ns.buffer, ns.byteOffset, ns.byteLength);
      if (u.byteLength !== 16) throw new TypeError('UUID namespace buffer must be 16 bytes');
      return u;
    }
    const raw = typeof ns === 'string' ? (UUIDV5_NAMESPACES[ns.toLowerCase()] || ns) : '';
    const hex = raw.replace(/-/g, '');
    if (!/^[0-9a-fA-F]{32}$/.test(hex)) throw new TypeError('Invalid UUID namespace');
    const out = new Uint8Array(16);
    for (let i = 0; i < 16; i++) out[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16);
    return out;
  }
  bunApi.randomUUIDv5 = function randomUUIDv5(name, namespace, encoding) {
    const nsBytes = parseUuidBytes(namespace);
    const nameBytes = typeof name === 'string'
      ? new TextEncoder().encode(name)
      : (name instanceof ArrayBuffer ? new Uint8Array(name)
        : (ArrayBuffer.isView(name) ? new Uint8Array(name.buffer, name.byteOffset, name.byteLength) : new TextEncoder().encode(String(name))));
    const combined = new Uint8Array(16 + nameBytes.byteLength);
    combined.set(nsBytes, 0);
    combined.set(nameBytes, 16);
    const hash = new Uint8Array(cryptoApi.createHash('sha1').update(combined).digest());
    const uuid = hash.subarray(0, 16);
    uuid[6] = (uuid[6] & 0x0f) | 0x50;
    uuid[8] = (uuid[8] & 0x3f) | 0x80;
    if (encoding === 'buffer') return Buffer.from(uuid);
    if (encoding === 'base64') return Buffer.from(uuid).toString('base64');
    if (encoding === 'base64url') return Buffer.from(uuid).toString('base64url');
    const hex = Buffer.from(uuid).toString('hex');
    return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20, 32)}`;
  };

  // Bun.readableStreamToBlob / readableStreamToFormData
  async function readAllStreamBytes(stream) {
    if (!stream || typeof stream.getReader !== 'function') throw new TypeError('Expected a ReadableStream');
    const reader = stream.getReader();
    const chunks = [];
    let total = 0;
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      const u8 = value instanceof Uint8Array ? value
        : (typeof value === 'string' ? new TextEncoder().encode(value)
          : (ArrayBuffer.isView(value) ? new Uint8Array(value.buffer, value.byteOffset, value.byteLength) : new Uint8Array(value)));
      chunks.push(u8);
      total += u8.byteLength;
    }
    const merged = new Uint8Array(total);
    let offset = 0;
    for (const c of chunks) { merged.set(c, offset); offset += c.byteLength; }
    return merged;
  }
  bunApi.readableStreamToBlob = function readableStreamToBlob(stream) {
    const syncBytes = _tryConsumeSyncStreamBytes(stream);
    if (syncBytes !== null) {
      return Promise.resolve(new Blob([syncBytes], { type: (stream && stream._homeBlobType) || '' }));
    }
    return readAllStreamBytes(stream).then((bytes) => new Blob([bytes]));
  };
  bunApi.readableStreamToFormData = async function readableStreamToFormData(stream, boundary) {
    const bytes = await readAllStreamBytes(stream);
    const contentType = boundary ? `multipart/form-data; boundary=${boundary}` : 'application/x-www-form-urlencoded';
    return await new Response(bytes, { headers: { 'content-type': contentType } }).formData();
  };

  // Bun.color(input, outputFormat)
  const CSS_NAMED_COLORS = {
    black: 0x000000, silver: 0xc0c0c0, gray: 0x808080, grey: 0x808080, white: 0xffffff,
    maroon: 0x800000, red: 0xff0000, purple: 0x800080, fuchsia: 0xff00ff, magenta: 0xff00ff,
    green: 0x008000, lime: 0x00ff00, olive: 0x808000, yellow: 0xffff00, navy: 0x000080,
    blue: 0x0000ff, teal: 0x008080, aqua: 0x00ffff, cyan: 0x00ffff, orange: 0xffa500,
    rebeccapurple: 0x663399, pink: 0xffc0cb, coral: 0xff7f50, crimson: 0xdc143c,
    gold: 0xffd700, indigo: 0x4b0082, violet: 0xee82ee, brown: 0xa52a2a,
    salmon: 0xfa8072, tomato: 0xff6347, turquoise: 0x40e0d0, skyblue: 0x87ceeb,
    steelblue: 0x4682b4, slategray: 0x708090, slategrey: 0x708090,
    darkgray: 0xa9a9a9, darkgrey: 0xa9a9a9, lightgray: 0xd3d3d3, lightgrey: 0xd3d3d3,
    darkblue: 0x00008b, darkgreen: 0x006400, darkred: 0x8b0000,
    lightblue: 0xadd8e6, lightgreen: 0x90ee90,
  };
  function clampByte(n) { return Math.max(0, Math.min(255, Math.round(n))); }
  function hslToRgb(h, s, l) {
    h = ((h % 360) + 360) % 360;
    s = Math.max(0, Math.min(1, s));
    l = Math.max(0, Math.min(1, l));
    const c = (1 - Math.abs(2 * l - 1)) * s;
    const x = c * (1 - Math.abs(((h / 60) % 2) - 1));
    const m = l - c / 2;
    let r = 0, g = 0, b = 0;
    if (h < 60) { r = c; g = x; }
    else if (h < 120) { r = x; g = c; }
    else if (h < 180) { g = c; b = x; }
    else if (h < 240) { g = x; b = c; }
    else if (h < 300) { r = x; b = c; }
    else { r = c; b = x; }
    return [clampByte((r + m) * 255), clampByte((g + m) * 255), clampByte((b + m) * 255)];
  }
  function rgbToHsl(r, g, b) {
    r /= 255; g /= 255; b /= 255;
    const max = Math.max(r, g, b), min = Math.min(r, g, b);
    const l = (max + min) / 2;
    let h = 0, s = 0;
    if (max !== min) {
      const d = max - min;
      s = l > 0.5 ? d / (2 - max - min) : d / (max + min);
      if (max === r) h = (g - b) / d + (g < b ? 6 : 0);
      else if (max === g) h = (b - r) / d + 2;
      else h = (r - g) / d + 4;
      h *= 60;
    }
    return [Math.round(h), Math.round(s * 100), Math.round(l * 100)];
  }
  function parseColorRgba(input) {
    if (typeof input === 'number') {
      if (!Number.isFinite(input) || input < 0 || input > 0xffffff) return null;
      const n = Math.floor(input);
      return [(n >>> 16) & 255, (n >>> 8) & 255, n & 255, 1];
    }
    if (Array.isArray(input)) {
      if (input.length < 3) return null;
      const r = Number(input[0]), g = Number(input[1]), b = Number(input[2]);
      if (!Number.isFinite(r) || !Number.isFinite(g) || !Number.isFinite(b)) return null;
      const rawA = input.length >= 4 ? Number(input[3]) : 1;
      const a = Number.isFinite(rawA) ? (rawA > 1 ? rawA / 255 : Math.max(0, Math.min(1, rawA))) : 1;
      return [clampByte(r), clampByte(g), clampByte(b), a];
    }
    if (input && typeof input === 'object') {
      if ('r' in input && 'g' in input && 'b' in input) {
        const r = Number(input.r), g = Number(input.g), b = Number(input.b);
        if (!Number.isFinite(r) || !Number.isFinite(g) || !Number.isFinite(b)) return null;
        const rawA = 'a' in input ? Number(input.a) : 1;
        const a = Number.isFinite(rawA) ? (rawA > 1 ? rawA / 255 : Math.max(0, Math.min(1, rawA))) : 1;
        return [clampByte(r), clampByte(g), clampByte(b), a];
      }
      return null;
    }
    if (typeof input !== 'string') return null;
    const s = input.trim().toLowerCase();
    if (!s) return null;
    if (s === 'transparent') return [0, 0, 0, 0];
    if (Object.prototype.hasOwnProperty.call(CSS_NAMED_COLORS, s)) {
      const n = CSS_NAMED_COLORS[s];
      return [(n >>> 16) & 255, (n >>> 8) & 255, n & 255, 1];
    }
    if (s[0] === '#') {
      const hex = s.slice(1);
      if (/^[0-9a-f]{3}$/.test(hex)) {
        return [parseInt(hex[0] + hex[0], 16), parseInt(hex[1] + hex[1], 16), parseInt(hex[2] + hex[2], 16), 1];
      }
      if (/^[0-9a-f]{4}$/.test(hex)) {
        return [parseInt(hex[0] + hex[0], 16), parseInt(hex[1] + hex[1], 16), parseInt(hex[2] + hex[2], 16), parseInt(hex[3] + hex[3], 16) / 255];
      }
      if (/^[0-9a-f]{6}$/.test(hex)) {
        return [parseInt(hex.slice(0, 2), 16), parseInt(hex.slice(2, 4), 16), parseInt(hex.slice(4, 6), 16), 1];
      }
      if (/^[0-9a-f]{8}$/.test(hex)) {
        return [parseInt(hex.slice(0, 2), 16), parseInt(hex.slice(2, 4), 16), parseInt(hex.slice(4, 6), 16), parseInt(hex.slice(6, 8), 16) / 255];
      }
      return null;
    }
    const rgbMatch = /^rgba?\(\s*([^)]+)\s*\)$/.exec(s);
    if (rgbMatch) {
      const parts = rgbMatch[1].replace(/\//g, ' ').split(/[\s,]+/).filter(Boolean);
      if (parts.length < 3 || parts.length > 4) return null;
      const parseChan = (p) => p.endsWith('%') ? (parseFloat(p) * 2.55) : parseFloat(p);
      const r = parseChan(parts[0]), g = parseChan(parts[1]), b = parseChan(parts[2]);
      if (!Number.isFinite(r) || !Number.isFinite(g) || !Number.isFinite(b)) return null;
      let a = 1;
      if (parts.length === 4) {
        a = parts[3].endsWith('%') ? parseFloat(parts[3]) / 100 : parseFloat(parts[3]);
        if (!Number.isFinite(a)) return null;
        a = Math.max(0, Math.min(1, a));
      }
      return [clampByte(r), clampByte(g), clampByte(b), a];
    }
    const hslMatch = /^hsla?\(\s*([^)]+)\s*\)$/.exec(s);
    if (hslMatch) {
      const parts = hslMatch[1].replace(/\//g, ' ').split(/[\s,]+/).filter(Boolean);
      if (parts.length < 3 || parts.length > 4) return null;
      let h = parseFloat(parts[0]);
      if (parts[0].endsWith('turn')) h *= 360;
      else if (parts[0].endsWith('rad')) h *= 180 / Math.PI;
      else if (parts[0].endsWith('grad')) h *= 0.9;
      const sat = parseFloat(parts[1]) / 100;
      const lig = parseFloat(parts[2]) / 100;
      if (!Number.isFinite(h) || !Number.isFinite(sat) || !Number.isFinite(lig)) return null;
      let a = 1;
      if (parts.length === 4) {
        a = parts[3].endsWith('%') ? parseFloat(parts[3]) / 100 : parseFloat(parts[3]);
        if (!Number.isFinite(a)) return null;
        a = Math.max(0, Math.min(1, a));
      }
      const [r, g, b] = hslToRgb(h, sat, lig);
      return [r, g, b, a];
    }
    return null;
  }
  bunApi.color = function color(input, outputFormat = 'css') {
    const rgba = parseColorRgba(input);
    if (!rgba) return null;
    const [r, g, b, a] = rgba;
    const hex2 = (n) => n.toString(16).padStart(2, '0');
    switch (outputFormat) {
      case 'hex': return `#${hex2(r)}${hex2(g)}${hex2(b)}`;
      case 'HEX': return `#${hex2(r)}${hex2(g)}${hex2(b)}`.toUpperCase();
      case 'number': return ((r << 16) | (g << 8) | b) >>> 0;
      case 'rgb': return `rgb(${r}, ${g}, ${b})`;
      case 'rgba': return `rgba(${r}, ${g}, ${b}, ${Number(a.toFixed(4))})`;
      case 'css': return a < 1 ? `rgba(${r}, ${g}, ${b}, ${Number(a.toFixed(4))})` : `rgb(${r}, ${g}, ${b})`;
      case 'hsl': { const [h, sat, lig] = rgbToHsl(r, g, b); return `hsl(${h}, ${sat}%, ${lig}%)`; }
      case '{rgb}': return { r, g, b };
      case '{rgba}': return { r, g, b, a };
      case '[rgb]': return [r, g, b];
      case '[rgba]': return [r, g, b, clampByte(a * 255)];
      case 'ansi':
      case 'ansi-16m': return `\x1b[38;2;${r};${g};${b}m`;
      case 'ansi-256': {
        const idx = (r === g && g === b)
          ? (r < 8 ? 16 : r > 248 ? 231 : Math.round(((r - 8) / 247) * 24) + 232)
          : 16 + 36 * Math.round((r / 255) * 5) + 6 * Math.round((g / 255) * 5) + Math.round((b / 255) * 5);
        return `\x1b[38;5;${idx}m`;
      }
      case 'ansi-16': {
        const bright = Math.max(r, g, b) > 170 ? 60 : 0;
        const code = 30 + (r > 127 ? 1 : 0) + (g > 127 ? 2 : 0) + (b > 127 ? 4 : 0) + bright;
        return `\x1b[${code}m`;
      }
      default:
        throw new Error(`Invalid output format: ${outputFormat}`);
    }
  };

  // Bun.sliceAnsi & Bun.wrapAnsi
  function parseSgrOps(params, prefix) {
    if (params === '') return [{ type: 'reset', seq: `${prefix}m` }];
    const rawParts = params.split(';');
    const ops = [];
    for (let i = 0; i < rawParts.length; i++) {
      const part = rawParts[i];
      if (part === '') {
        ops.push({ type: 'reset', seq: `${prefix}0m` });
        continue;
      }
      // Colon-delimited subparameters (e.g. 38:2:255:0:0 or 4:3)
      const colonIdx = part.indexOf(':');
      const head = colonIdx === -1 ? parseInt(part, 10) : parseInt(part.slice(0, colonIdx), 10);
      if (Number.isNaN(head)) continue;
      if (head === 0) {
        ops.push({ type: 'reset', seq: `${prefix}0m` });
        continue;
      }
      // Extended colors with semicolon parameters: 38;5;n / 38;2;r;g;b (and 48 / 58)
      if ((head === 38 || head === 48 || head === 58) && colonIdx === -1) {
        const mode = i + 1 < rawParts.length ? parseInt(rawParts[i + 1], 10) : NaN;
        let full = part;
        if (mode === 5 && i + 2 < rawParts.length) {
          full = `${part};${rawParts[i + 1]};${rawParts[i + 2]}`;
          i += 2;
        } else if (mode === 2 && i + 4 < rawParts.length) {
          full = `${part};${rawParts[i + 1]};${rawParts[i + 2]};${rawParts[i + 3]};${rawParts[i + 4]}`;
          i += 4;
        }
        const cat = head === 38 ? 'fg' : (head === 48 ? 'bg' : 'ulColor');
        const close = head === 38 ? '\x1b[39m' : (head === 48 ? '\x1b[49m' : '\x1b[59m');
        ops.push({ type: 'open', cat, open: `${prefix}${full}m`, close });
        continue;
      }
      if (head === 38 || head === 48 || head === 58) {
        const cat = head === 38 ? 'fg' : (head === 48 ? 'bg' : 'ulColor');
        const close = head === 38 ? '\x1b[39m' : (head === 48 ? '\x1b[49m' : '\x1b[59m');
        ops.push({ type: 'open', cat, open: `${prefix}${part}m`, close });
        continue;
      }
      // Foreground / Background standard & bright
      if ((head >= 30 && head <= 37) || (head >= 90 && head <= 97)) {
        ops.push({ type: 'open', cat: 'fg', open: `${prefix}${part}m`, close: '\x1b[39m' });
        continue;
      }
      if ((head >= 40 && head <= 47) || (head >= 100 && head <= 107)) {
        ops.push({ type: 'open', cat: 'bg', open: `${prefix}${part}m`, close: '\x1b[49m' });
        continue;
      }
      // Standard SGR modifiers
      if (head === 1 || head === 2) { ops.push({ type: 'open', cat: 'intensity', open: `${prefix}${part}m`, close: '\x1b[22m' }); continue; }
      if (head === 3) { ops.push({ type: 'open', cat: 'italic', open: `${prefix}${part}m`, close: '\x1b[23m' }); continue; }
      if (head === 4) { ops.push({ type: 'open', cat: 'underline', open: `${prefix}${part}m`, close: '\x1b[24m' }); continue; }
      if (head === 5 || head === 6) { ops.push({ type: 'open', cat: 'blink', open: `${prefix}${part}m`, close: '\x1b[25m' }); continue; }
      if (head === 7) { ops.push({ type: 'open', cat: 'inverse', open: `${prefix}${part}m`, close: '\x1b[27m' }); continue; }
      if (head === 8) { ops.push({ type: 'open', cat: 'hidden', open: `${prefix}${part}m`, close: '\x1b[28m' }); continue; }
      if (head === 9) { ops.push({ type: 'open', cat: 'strike', open: `${prefix}${part}m`, close: '\x1b[29m' }); continue; }
      if (head === 53) { ops.push({ type: 'open', cat: 'overline', open: `${prefix}${part}m`, close: '\x1b[55m' }); continue; }
      // Close codes
      if (head === 22) { ops.push({ type: 'close', cat: 'intensity', seq: `${prefix}22m` }); continue; }
      if (head === 23) { ops.push({ type: 'close', cat: 'italic', seq: `${prefix}23m` }); continue; }
      if (head === 24) { ops.push({ type: 'close', cat: 'underline', seq: `${prefix}24m` }); continue; }
      if (head === 25) { ops.push({ type: 'close', cat: 'blink', seq: `${prefix}25m` }); continue; }
      if (head === 27) { ops.push({ type: 'close', cat: 'inverse', seq: `${prefix}27m` }); continue; }
      if (head === 28) { ops.push({ type: 'close', cat: 'hidden', seq: `${prefix}28m` }); continue; }
      if (head === 29) { ops.push({ type: 'close', cat: 'strike', seq: `${prefix}29m` }); continue; }
      if (head === 39) { ops.push({ type: 'close', cat: 'fg', seq: `${prefix}39m` }); continue; }
      if (head === 49) { ops.push({ type: 'close', cat: 'bg', seq: `${prefix}49m` }); continue; }
      if (head === 55) { ops.push({ type: 'close', cat: 'overline', seq: `${prefix}55m` }); continue; }
      if (head === 59) { ops.push({ type: 'close', cat: 'ulColor', seq: `${prefix}59m` }); continue; }
      // Unknown SGR code closes with full reset (\x1b[0m)
      ops.push({ type: 'open', cat: `unknown:${head}`, open: `${prefix}${part}m`, close: '\x1b[0m' });
    }
    return ops;
  }

  function applySgrOp(stack, op) {
    if (op.type === 'reset') {
      const had = stack.length > 0;
      stack.length = 0;
      return had;
    }
    if (op.type === 'close') {
      let removed = false;
      for (let i = stack.length - 1; i >= 0; i--) {
        if (stack[i].cat === op.cat) {
          stack.splice(i, 1);
          removed = true;
        }
      }
      return removed;
    }
    // Replace existing style of same category and move to top of stack
    for (let i = stack.length - 1; i >= 0; i--) {
      if (stack[i].cat === op.cat) stack.splice(i, 1);
    }
    stack.push(op);
    return true;
  }

  function isPurePrintableAscii(str) {
    for (let i = 0; i < str.length; i++) {
      const c = str.charCodeAt(i);
      if (c < 0x20 || c > 0x7e) return false;
    }
    return true;
  }

  bunApi.sliceAnsi = function sliceAnsi(str, start, end, optionsOrEllipsis, ambiguousArg) {
    const text = String(str);
    let ellipsis = '';
    let ambiguousIsNarrow = true;
    if (typeof optionsOrEllipsis === 'string') {
      ellipsis = optionsOrEllipsis;
      if (ambiguousArg !== undefined) ambiguousIsNarrow = Boolean(ambiguousArg);
    } else if (typeof optionsOrEllipsis === 'boolean') {
      ambiguousIsNarrow = optionsOrEllipsis;
    } else if (optionsOrEllipsis && typeof optionsOrEllipsis === 'object') {
      if (typeof optionsOrEllipsis.ellipsis === 'string') ellipsis = optionsOrEllipsis.ellipsis;
      if (optionsOrEllipsis.ambiguousIsNarrow !== undefined) ambiguousIsNarrow = Boolean(optionsOrEllipsis.ambiguousIsNarrow);
    } else if (ambiguousArg !== undefined) {
      ambiguousIsNarrow = Boolean(ambiguousArg);
    }

    const startNum = (start === undefined || start === null) ? 0 : Math.trunc(Number(start));
    const endIsUndef = (end === undefined || end === null);
    const endNum = endIsUndef ? undefined : (end === Infinity ? Infinity : (end === -Infinity ? -Infinity : Math.trunc(Number(end))));

    if (text.length === 0) return '';

    // Zero-copy & pure printable ASCII fast path
    if (isPurePrintableAscii(text)) {
      const total = text.length;
      if (startNum === 0 && endIsUndef && ellipsis.length === 0) return text;
      const s = startNum < 0 ? Math.max(0, total + startNum) : Math.max(0, startNum);
      const e = endIsUndef ? total : (endNum < 0 ? Math.max(0, total + endNum) : Math.max(0, endNum));
      if (s >= e || s >= total) return '';
      const clampedEnd = Math.min(e, total);
      const cutStart = s > 0;
      const cutEnd = clampedEnd < total;
      if (ellipsis.length === 0 || (!cutStart && !cutEnd)) {
        if (s === 0 && clampedEnd === total) return text;
        return text.slice(s, clampedEnd);
      }
      const ew = bunApi.stringWidth(ellipsis, { ambiguousIsNarrow });
      if (ew <= 0) return text.slice(s, clampedEnd);
      const cs = cutStart ? s + ew : s;
      const ce = cutEnd ? clampedEnd - ew : clampedEnd;
      if (cs >= ce) {
        return cutEnd ? ellipsis : (cutStart ? ellipsis : '');
      }
      return (cutStart ? ellipsis : '') + text.slice(cs, ce) + (cutEnd ? ellipsis : '');
    }

    // Tokenize into ANSI tokens and grapheme clusters (preserving ANSI inside grapheme clusters)
    const items = [];
    let curCluster = null;
    let totalWidth = 0;
    const len = text.length;
    for (let i = 0; i < len;) {
      const ansi = scanAnsiSequence(text, i);
      if (ansi) {
        if (curCluster !== null) {
          // Hold ANSI tokens after a cluster tentatively; if next scalar joins the cluster,
          // they belong inside the cluster; otherwise they are standalone tokens between clusters.
          if (!curCluster.pendingAnsi) curCluster.pendingAnsi = [];
          curCluster.pendingAnsi.push(ansi);
        } else {
          items.push({ type: 'ansi', token: ansi });
        }
        i = ansi.end;
        continue;
      }
      const cp = text.codePointAt(i);
      const step = cp > 0xffff ? 2 : 1;
      const ch = text.slice(i, i + step);
      if (curCluster !== null && shouldJoinGrapheme(curCluster.state.lastCp, cp, curCluster.state.riCount)) {
        if (curCluster.pendingAnsi) {
          for (let k = 0; k < curCluster.pendingAnsi.length; k++) {
            curCluster.parts.push({ type: 'ansi', token: curCluster.pendingAnsi[k] });
          }
          curCluster.pendingAnsi = null;
        }
        addToGraphemeState(curCluster.state, cp, ambiguousIsNarrow);
        curCluster.parts.push({ type: 'text', text: ch });
      } else {
        if (curCluster !== null) {
          const w = graphemeStateWidth(curCluster.state);
          curCluster.colStart = totalWidth;
          curCluster.width = w;
          totalWidth += w;
          const trailing = curCluster.pendingAnsi;
          curCluster.pendingAnsi = null;
          items.push(curCluster);
          if (trailing) {
            for (let k = 0; k < trailing.length; k++) items.push({ type: 'ansi', token: trailing[k] });
          }
        }
        curCluster = {
          type: 'cluster',
          state: createGraphemeState(cp, ambiguousIsNarrow),
          parts: [{ type: 'text', text: ch }],
          pendingAnsi: null,
          colStart: 0,
          width: 0,
        };
      }
      i += step;
    }
    if (curCluster !== null) {
      const w = graphemeStateWidth(curCluster.state);
      curCluster.colStart = totalWidth;
      curCluster.width = w;
      totalWidth += w;
      const trailing = curCluster.pendingAnsi;
      curCluster.pendingAnsi = null;
      items.push(curCluster);
      if (trailing) {
        for (let k = 0; k < trailing.length; k++) items.push({ type: 'ansi', token: trailing[k] });
      }
    }

    const s = startNum < 0 ? Math.max(0, totalWidth + startNum) : Math.max(0, startNum);
    const e = endIsUndef ? totalWidth : (endNum < 0 ? Math.max(0, totalWidth + endNum) : Math.max(0, endNum));
    if (s >= e || s >= totalWidth) return '';

    const clampedEnd = Math.min(e, totalWidth);
    const cutStart = s > 0;
    const cutEnd = clampedEnd < totalWidth;
    const ew = ellipsis.length > 0 ? bunApi.stringWidth(ellipsis, { ambiguousIsNarrow }) : 0;
    const showStartEllipsis = ew > 0 && cutStart;
    const showEndEllipsis = ew > 0 && cutEnd;
    const contentStart = showStartEllipsis ? s + ew : s;
    const contentEnd = showEndEllipsis ? clampedEnd - ew : clampedEnd;

    // Determine which clusters fall inside the content window
    const sgrStack = [];
    let activeLink = null;
    let out = '';
    let started = false;
    let emittedAny = false;
    let lastIncludedItemIdx = -1;

    const openState = () => {
      if (started) return;
      started = true;
      for (let k = 0; k < sgrStack.length; k++) out += sgrStack[k].open;
      if (showStartEllipsis) out += ellipsis;
      if (activeLink) out += activeLink.seq;
    };

    const processAnsiToken = (tok, emitNow) => {
      if (tok.kind === 'sgr') {
        const ops = parseSgrOps(tok.params, tok.prefix);
        for (let k = 0; k < ops.length; k++) {
          const op = ops[k];
          const changed = applySgrOp(sgrStack, op);
          if (emitNow) {
            if (op.type === 'open') out += op.open;
            else if (changed) out += op.seq;
          }
        }
      } else if (tok.kind === 'osc8_open') {
        activeLink = tok;
        if (emitNow) out += tok.seq;
      } else if (tok.kind === 'osc8_close') {
        const hadLink = activeLink !== null;
        activeLink = null;
        if (emitNow && hadLink) out += tok.seq;
      } else if (tok.kind === 'control') {
        if (emitNow) out += tok.seq;
      }
    };

    // Degenerate ellipsis case: budget <= ellipsis width
    if ((showStartEllipsis || showEndEllipsis) && contentStart >= contentEnd) {
      for (let idx = 0; idx < items.length; idx++) {
        const item = items[idx];
        if (item.type === 'ansi') {
          processAnsiToken(item.token, false);
        } else {
          if (item.colStart >= s) break;
          for (let p = 0; p < item.parts.length; p++) {
            if (item.parts[p].type === 'ansi') processAnsiToken(item.parts[p].token, false);
          }
        }
      }
      for (let k = 0; k < sgrStack.length; k++) out += sgrStack[k].open;
      out += ellipsis;
      for (let k = sgrStack.length - 1; k >= 0; k--) out += sgrStack[k].close;
      return out;
    }

    for (let idx = 0; idx < items.length; idx++) {
      const item = items[idx];
      if (item.type === 'ansi') {
        if (!started) {
          processAnsiToken(item.token, false);
        } else {
          // Defer emitting ANSI tokens until we know whether another cluster is included
          // (handled below via pendingBetween)
          break;
        }
        continue;
      }
      const inRange = showEndEllipsis
        ? (item.width === 0 ? (item.colStart >= contentStart && item.colStart < contentEnd)
                            : (item.colStart >= contentStart && item.colStart + item.width <= contentEnd))
        : (item.colStart >= contentStart && item.colStart < contentEnd);
      if (inRange) {
        openState();
        for (let p = 0; p < item.parts.length; p++) {
          const part = item.parts[p];
          if (part.type === 'text') out += part.text;
          else processAnsiToken(part.token, true);
        }
        emittedAny = true;
        lastIncludedItemIdx = idx;
        // Now continue scanning subsequent items with pendingBetween buffering
        let pendingBetween = [];
        for (let j = idx + 1; j < items.length; j++) {
          const next = items[j];
          if (next.type === 'ansi') {
            pendingBetween.push(next.token);
            continue;
          }
          const nextInRange = showEndEllipsis
            ? (next.width === 0 ? (next.colStart >= contentStart && next.colStart < contentEnd)
                                : (next.colStart >= contentStart && next.colStart + next.width <= contentEnd))
            : (next.colStart >= contentStart && next.colStart < contentEnd);
          if (nextInRange) {
            for (let b = 0; b < pendingBetween.length; b++) {
              processAnsiToken(pendingBetween[b], true);
            }
            pendingBetween = [];
            for (let p = 0; p < next.parts.length; p++) {
              const part = next.parts[p];
              if (part.type === 'text') out += part.text;
              else processAnsiToken(part.token, true);
            }
            lastIncludedItemIdx = j;
          } else {
            break;
          }
        }
        // Check trailing close tokens immediately after the last included cluster
        for (let j = lastIncludedItemIdx + 1; j < items.length; j++) {
          const next = items[j];
          if (next.type !== 'ansi') break;
          const tok = next.token;
          if (tok.kind === 'osc8_close' && activeLink !== null && !showEndEllipsis) {
            activeLink = null;
            out += tok.seq;
          } else if (tok.kind === 'sgr' && !showEndEllipsis) {
            const ops = parseSgrOps(tok.params, tok.prefix);
            let hasOpen = false;
            for (let k = 0; k < ops.length; k++) if (ops[k].type === 'open') { hasOpen = true; break; }
            if (!hasOpen) {
              for (let k = 0; k < ops.length; k++) {
                const op = ops[k];
                if (applySgrOp(sgrStack, op)) out += op.seq;
              }
            } else {
              break;
            }
          } else if (tok.kind === 'osc8_open' || tok.kind === 'sgr') {
            break;
          }
        }
        break;
      } else {
        // Cluster before start: still apply any ANSI embedded inside it to keep state accurate
        for (let p = 0; p < item.parts.length; p++) {
          if (item.parts[p].type === 'ansi') processAnsiToken(item.parts[p].token, false);
        }
        if (item.colStart >= contentEnd) break;
      }
    }

    if (!emittedAny) {
      if (showStartEllipsis || showEndEllipsis) {
        for (let k = 0; k < sgrStack.length; k++) out += sgrStack[k].open;
        out += ellipsis;
        for (let k = sgrStack.length - 1; k >= 0; k--) out += sgrStack[k].close;
        return out;
      }
      return '';
    }

    if (activeLink !== null) {
      out += `${activeLink.prefix}8;;${activeLink.terminator}`;
      activeLink = null;
    }
    if (showEndEllipsis) out += ellipsis;
    if (sgrStack.length > 0) {
      for (let k = sgrStack.length - 1; k >= 0; k--) out += sgrStack[k].close;
    }
    return out;
  };

  // Bun.wrapAnsi (port of chalk/wrap-ansi + Bun semantics)
  function wrapAnsiSgrClose(code) {
    if ((code >= 30 && code <= 37) || (code >= 90 && code <= 97)) return 39;
    if ((code >= 40 && code <= 47) || (code >= 100 && code <= 107)) return 49;
    return 0;
  }

  function trimRowSpacesPreservingAnsi(row, trimStart, trimEnd) {
    // Split row into ANSI tokens and single characters
    const parts = [];
    for (let i = 0; i < row.length;) {
      const ansi = scanAnsiSequence(row, i);
      if (ansi) {
        parts.push({ ansi: true, text: ansi.seq });
        i = ansi.end;
      } else {
        parts.push({ ansi: false, text: row[i] });
        i++;
      }
    }
    if (trimStart) {
      for (let i = 0; i < parts.length; i++) {
        if (parts[i].ansi) continue;
        if (parts[i].text === ' ') { parts[i].text = ''; continue; }
        break;
      }
    }
    if (trimEnd) {
      for (let i = parts.length - 1; i >= 0; i--) {
        if (parts[i].ansi) continue;
        if (parts[i].text === ' ') { parts[i].text = ''; continue; }
        break;
      }
    }
    let res = '';
    for (let i = 0; i < parts.length; i++) res += parts[i].text;
    return res;
  }

  function splitIntoWrapClusters(str, ambiguousIsNarrow) {
    const out = [];
    let cur = null;
    for (let i = 0; i < str.length;) {
      const ansi = scanAnsiSequence(str, i);
      if (ansi) {
        if (cur !== null) {
          out.push({ text: cur.text, width: graphemeStateWidth(cur.state), isAnsi: false });
          cur = null;
        }
        out.push({ text: ansi.seq, width: 0, isAnsi: true });
        i = ansi.end;
        continue;
      }
      const cp = str.codePointAt(i);
      const step = cp > 0xffff ? 2 : 1;
      const ch = str.slice(i, i + step);
      if (cur !== null && shouldJoinGrapheme(cur.state.lastCp, cp, cur.state.riCount)) {
        addToGraphemeState(cur.state, cp, ambiguousIsNarrow);
        cur.text += ch;
      } else {
        if (cur !== null) {
          out.push({ text: cur.text, width: graphemeStateWidth(cur.state), isAnsi: false });
        }
        cur = { text: ch, state: createGraphemeState(cp, ambiguousIsNarrow) };
      }
      i += step;
    }
    if (cur !== null) {
      out.push({ text: cur.text, width: graphemeStateWidth(cur.state), isAnsi: false });
    }
    return out;
  }

  function wrapWordIntoRows(rows, word, columns, ambiguousIsNarrow) {
    const clusters = splitIntoWrapClusters(word, ambiguousIsNarrow);
    let visible = bunApi.stringWidth(rows[rows.length - 1], { ambiguousIsNarrow });
    for (let i = 0; i < clusters.length; i++) {
      const cl = clusters[i];
      if (cl.isAnsi) {
        rows[rows.length - 1] += cl.text;
        continue;
      }
      if (visible + cl.width > columns && visible > 0) {
        rows.push('');
        visible = 0;
      }
      rows[rows.length - 1] += cl.text;
      visible += cl.width;
      if (visible === columns && i < clusters.length - 1) {
        // Check if any non-ANSI clusters remain in this word before opening a new row
        let hasMoreVisible = false;
        for (let k = i + 1; k < clusters.length; k++) {
          if (!clusters[k].isAnsi) { hasMoreVisible = true; break; }
        }
        if (hasMoreVisible) {
          rows.push('');
          visible = 0;
        }
      }
    }
  }

  function wrapAnsiSingleLine(line, columns, hard, wordWrap, trim, ambiguousIsNarrow) {
    if (trim && line.trim() === '') return '';
    const words = line.split(' ');
    const wordLengths = new Array(words.length);
    for (let i = 0; i < words.length; i++) {
      wordLengths[i] = bunApi.stringWidth(words[i], { ambiguousIsNarrow });
    }
    const rows = [''];

    for (let i = 0; i < words.length; i++) {
      const word = words[i];
      const wordLength = wordLengths[i];
      if (trim) {
        rows[rows.length - 1] = trimRowSpacesPreservingAnsi(rows[rows.length - 1], true, false);
      }
      let rowLength = bunApi.stringWidth(rows[rows.length - 1], { ambiguousIsNarrow });

      if (i !== 0) {
        if (rowLength >= columns && (!wordWrap || !trim)) {
          rows.push('');
          rowLength = 0;
        }
        if (rowLength > 0 || !trim) {
          rows[rows.length - 1] += ' ';
          rowLength++;
        }
      }

      if (hard && wordLength > columns) {
        const remainingColumns = columns - rowLength;
        const breaksStartingThisLine = 1 + Math.floor((wordLength - remainingColumns - 1) / columns);
        const breaksStartingNextLine = Math.floor((wordLength - 1) / columns);
        if (breaksStartingNextLine < breaksStartingThisLine) {
          rows.push('');
        }
        wrapWordIntoRows(rows, word, columns, ambiguousIsNarrow);
        continue;
      }

      if (rowLength + wordLength > columns && rowLength > 0 && wordLength > 0) {
        if (!wordWrap && rowLength < columns) {
          wrapWordIntoRows(rows, word, columns, ambiguousIsNarrow);
          continue;
        }
        rows.push('');
      }

      if (rowLength + wordLength > columns && !wordWrap) {
        wrapWordIntoRows(rows, word, columns, ambiguousIsNarrow);
        continue;
      }

      rows[rows.length - 1] += word;
    }

    if (trim) {
      for (let i = 0; i < rows.length; i++) {
        rows[i] = trimRowSpacesPreservingAnsi(rows[i], false, true);
      }
    }

    const pre = rows.join('\n');
    // Pass 2: close and reopen active single fg/bg SGR color and OSC 8 hyperlink across line breaks
    let out = '';
    let escapeCode = 0;
    let escapeUrl = '';
    for (let i = 0; i < pre.length;) {
      const ch = pre[i];
      if (ch === '\n') {
        if (escapeUrl) out += '\x1b]8;;\x07';
        if (escapeCode) out += `\x1b[${wrapAnsiSgrClose(escapeCode)}m`;
        out += '\n';
        if (escapeCode) out += `\x1b[${escapeCode}m`;
        if (escapeUrl) out += `\x1b]8;;${escapeUrl}\x07`;
        i++;
        continue;
      }
      const ansi = scanAnsiSequence(pre, i);
      if (ansi) {
        out += ansi.seq;
        if (ansi.kind === 'sgr' && ansi.params.indexOf(';') === -1 && ansi.params.indexOf(':') === -1) {
          const code = ansi.params === '' ? 0 : parseInt(ansi.params, 10);
          if (code === 0) {
            escapeCode = 0;
          } else if (wrapAnsiSgrClose(code) !== 0) {
            escapeCode = code;
          } else if (escapeCode && code === wrapAnsiSgrClose(escapeCode)) {
            escapeCode = 0;
          }
        } else if (ansi.kind === 'osc8_open') {
          escapeUrl = ansi.url;
        } else if (ansi.kind === 'osc8_close') {
          escapeUrl = '';
        }
        i = ansi.end;
        continue;
      }
      out += ch;
      i++;
    }
    return out;
  }

  bunApi.wrapAnsi = function wrapAnsi(str, columns, options) {
    const text = String(str);
    const cols = Number(columns);
    if (!Number.isFinite(cols) || cols <= 0) return text;
    const width = Math.floor(cols);
    if (width <= 0) return text;
    const hard = Boolean(options && options.hard);
    const wordWrap = options && options.wordWrap !== undefined ? Boolean(options.wordWrap) : true;
    const trim = options && options.trim !== undefined ? Boolean(options.trim) : true;
    const ambiguousIsNarrow = options && options.ambiguousIsNarrow !== undefined ? Boolean(options.ambiguousIsNarrow) : true;

    const normalized = text.replace(/\r\n/g, '\n');
    const lines = normalized.split('\n');
    const out = new Array(lines.length);
    for (let i = 0; i < lines.length; i++) {
      out[i] = wrapAnsiSingleLine(lines[i], width, hard, wordWrap, trim, ambiguousIsNarrow);
    }
    return out.join('\n');
  };

  // Bun.shrink()
  if (typeof bunApi.shrink !== 'function') {
    bunApi.shrink = function shrink() {
      if (typeof bunApi.gc === 'function') bunApi.gc(true);
    };
  }

  // Bun.generateHeapSnapshot(format?, type?)
  if (typeof bunApi.generateHeapSnapshot !== 'function') {
    bunApi.generateHeapSnapshot = function generateHeapSnapshot(format, type) {
      const mem = (typeof process !== 'undefined' && typeof process.memoryUsage === 'function')
        ? process.memoryUsage()
        : { rss: 0, heapTotal: 0, heapUsed: 0, external: 0 };
      if (format === 'v8') {
        const v8Snap = {
          snapshot: {
            meta: {
              node_fields: ['type', 'name', 'id', 'self_size', 'edge_count', 'trace_node_id', 'detachedness'],
              node_types: [['hidden', 'array', 'string', 'object', 'code', 'closure', 'regexp', 'number', 'native', 'synthetic', 'concatenated string', 'sliced string', 'symbol', 'bigint'], 'string', 'number', 'number', 'number', 'number', 'number'],
              edge_fields: ['type', 'name_or_index', 'to_node'],
              edge_types: [['context', 'element', 'property', 'internal', 'hidden', 'shortcut', 'weak'], 'string_or_number', 'node'],
            },
            node_count: 2,
            edge_count: 1,
          },
          nodes: [9, 1, 1, 0, 1, 0, 0, 3, 2, 2, Math.max(0, Number(mem.heapUsed) || 0), 0, 0, 0],
          edges: [3, 2, 7],
          strings: ['', '(GC roots)', 'globalThis'],
        };
        const json = JSON.stringify(v8Snap);
        if (type === 'arraybuffer') {
          const u8 = new TextEncoder().encode(json);
          return u8.buffer.slice(u8.byteOffset, u8.byteOffset + u8.byteLength);
        }
        return json;
      }
      return {
        version: 2,
        type: 'Inspector',
        nodes: [1, Math.max(0, Number(mem.heapUsed) || 0), 0, 0],
        nodeClassNames: ['globalThis'],
        edges: [],
        edgeTypes: ['Internal', 'Property', 'Index', 'Variable'],
        edgeNames: [],
      };
    };
  }

  // Bun.FileSystemRouter (Next.js-style file-system router)
  if (typeof bunApi.FileSystemRouter !== 'function') {
    class MatchedRoute {
      constructor(info) {
        this.filePath = info.filePath;
        this.kind = info.kind;
        this.name = info.name;
        this.params = info.params;
        this.pathname = info.pathname;
        this.query = info.query;
        this.scriptSrc = info.scriptSrc;
        this.src = info.src;
      }
    }
    const DEFAULT_ROUTER_EXTS = ['.tsx', '.jsx', '.ts', '.mts', '.cts', '.js', '.mjs', '.cjs'];
    function normalizeRouteUrl(origin, prefix, relPath) {
      const cleanRel = relPath.replace(/^\/+/, '');
      const cleanPrefix = prefix ? ('/' + String(prefix).replace(/^\/+|\/+$/g, '')) : '';
      const cleanOrigin = origin ? String(origin).replace(/\/+$/, '') : '';
      return `${cleanOrigin}${cleanPrefix}/${cleanRel}`;
    }
    function parseSegmentKind(seg) {
      if (seg.startsWith('[[...') && seg.endsWith(']]') && seg.length > 7) {
        return { kind: 'optional-catch-all', param: seg.slice(5, -2) };
      }
      if (seg.startsWith('[...') && seg.endsWith(']') && seg.length > 5) {
        return { kind: 'catch-all', param: seg.slice(4, -1) };
      }
      if (seg.startsWith('[') && seg.endsWith(']') && seg.length > 2) {
        return { kind: 'dynamic', param: seg.slice(1, -1) };
      }
      return { kind: 'exact', literal: seg };
    }
    class FileSystemRouter {
      constructor(options) {
        if (!options || typeof options !== 'object') {
          throw new TypeError('FileSystemRouter requires an options object');
        }
        const style = options.style || 'nextjs';
        if (style !== 'nextjs') {
          throw new TypeError(`Unsupported FileSystemRouter style: ${style}`);
        }
        if (typeof options.dir !== 'string' || !options.dir) {
          throw new TypeError('FileSystemRouter requires a non-empty dir string');
        }
        this.style = style;
        const resolvedDir = posixPath.resolve(options.dir);
        let realDir = resolvedDir;
        try { if (typeof fs.realpathSync === 'function') realDir = fs.realpathSync(resolvedDir); } catch {}
        this.dir = realDir;
        this.origin = options.origin || '';
        this.assetPrefix = options.assetPrefix || '';
        this._extensions = Array.isArray(options.fileExtensions) && options.fileExtensions.length > 0
          ? options.fileExtensions.map((e) => (e.startsWith('.') ? e : '.' + e))
          : DEFAULT_ROUTER_EXTS;
        this.routes = {};
        this._compiled = [];
        this.reload();
      }
      reload() {
        const routes = {};
        const compiled = [];
        const walk = (curDir, relDir) => {
          let entries;
          try { entries = fs.readdirSync(curDir); } catch { return; }
          entries.sort();
          for (const entry of entries) {
            if (entry.startsWith('.')) continue;
            const full = posixPath.join(curDir, entry);
            let st;
            try { st = fs.statSync(full); } catch { continue; }
            const rel = relDir ? `${relDir}/${entry}` : entry;
            if (st.isDirectory()) {
              walk(full, rel);
              continue;
            }
            if (!st.isFile()) continue;
            const ext = this._extensions.find((e) => entry.endsWith(e));
            if (!ext) continue;
            const baseNoExt = entry.slice(0, -ext.length);
            const relParts = relDir ? relDir.split('/') : [];
            const routeParts = baseNoExt === 'index' ? relParts.slice() : relParts.concat([baseNoExt]);
            const routeName = '/' + routeParts.join('/');
            const parsedSegments = routeParts.map(parseSegmentKind);
            let kind = 'exact';
            for (const ps of parsedSegments) {
              if (ps.kind === 'optional-catch-all') { kind = 'optional-catch-all'; break; }
              if (ps.kind === 'catch-all') { kind = 'catch-all'; break; }
              if (ps.kind === 'dynamic') kind = 'dynamic';
            }
            routes[routeName] = full;
            compiled.push({
              name: routeName,
              filePath: full,
              relPath: rel,
              kind,
              segments: parsedSegments,
            });
          }
        };
        walk(this.dir, '');
        const kindRank = { exact: 0, dynamic: 1, 'catch-all': 2, 'optional-catch-all': 3 };
        compiled.sort((a, b) => {
          const dr = kindRank[a.kind] - kindRank[b.kind];
          if (dr !== 0) return dr;
          return b.segments.length - a.segments.length || a.name.localeCompare(b.name);
        });
        this.routes = routes;
        this._compiled = compiled;
      }
      match(input) {
        let raw = typeof input === 'string' ? input : (input && typeof input.url === 'string' ? input.url : '');
        if (!raw) return null;
        let pathnameWithQuery = raw;
        let pathOnly = raw;
        let queryString = '';
        try {
          if (/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(raw)) {
            const u = new URL(raw);
            pathOnly = u.pathname;
            queryString = u.search ? u.search.slice(1) : '';
            pathnameWithQuery = u.pathname + u.search;
          } else {
            const qIdx = raw.indexOf('?');
            if (qIdx >= 0) {
              pathOnly = raw.slice(0, qIdx);
              queryString = raw.slice(qIdx + 1);
            }
            if (!pathOnly.startsWith('/')) pathOnly = '/' + pathOnly;
            pathnameWithQuery = queryString ? `${pathOnly}?${queryString}` : pathOnly;
          }
        } catch {
          return null;
        }
        const trimmedPath = pathOnly.length > 1 && pathOnly.endsWith('/') ? pathOnly.slice(0, -1) : pathOnly;
        const reqSegs = trimmedPath === '/' ? [] : trimmedPath.slice(1).split('/');
        const baseQuery = {};
        if (queryString) {
          const sp = new URLSearchParams(queryString);
          sp.forEach((v, k) => { baseQuery[k] = v; });
        }
        for (const entry of this._compiled) {
          const params = {};
          let matched = true;
          let ri = 0;
          for (let si = 0; si < entry.segments.length; si++) {
            const seg = entry.segments[si];
            if (seg.kind === 'optional-catch-all') {
              params[seg.param] = reqSegs.slice(ri).join('/');
              ri = reqSegs.length;
              break;
            }
            if (seg.kind === 'catch-all') {
              if (ri >= reqSegs.length) { matched = false; break; }
              params[seg.param] = reqSegs.slice(ri).join('/');
              ri = reqSegs.length;
              break;
            }
            if (ri >= reqSegs.length) { matched = false; break; }
            if (seg.kind === 'dynamic') {
              params[seg.param] = decodeURIComponent(reqSegs[ri]);
              ri++;
            } else if (seg.literal === reqSegs[ri]) {
              ri++;
            } else {
              matched = false;
              break;
            }
          }
          if (!matched || ri !== reqSegs.length) continue;
          const query = Object.assign({}, baseQuery, params);
          const urlStr = normalizeRouteUrl(this.origin, this.assetPrefix, entry.relPath);
          return new MatchedRoute({
            filePath: entry.filePath,
            kind: entry.kind,
            name: entry.name,
            params,
            pathname: pathnameWithQuery,
            query,
            scriptSrc: urlStr,
            src: urlStr,
          });
        }
        return null;
      }
    }
    bunApi.FileSystemRouter = FileSystemRouter;
  }

  // Bun.XML ({ parse, stringify })
  if (!bunApi.XML || typeof bunApi.XML.parse !== 'function') {
    const XML_ENTITIES = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'" };
    function unescapeXml(str) {
      return str.replace(/&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);/g, (m, code) => {
        if (code[0] === '#') {
          const cp = code[1] === 'x' || code[1] === 'X'
            ? parseInt(code.slice(2), 16)
            : parseInt(code.slice(1), 10);
          return Number.isFinite(cp) ? String.fromCodePoint(cp) : m;
        }
        return XML_ENTITIES[code] !== undefined ? XML_ENTITIES[code] : m;
      });
    }
    function escapeXmlText(str) {
      return String(str).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
    }
    function escapeXmlAttr(str) {
      return escapeXmlText(str).replace(/"/g, '&quot;');
    }
    function xmlParse(input, options) {
      if (typeof input !== 'string') {
        if (ArrayBuffer.isView(input)) {
          input = new TextDecoder().decode(new Uint8Array(input.buffer, input.byteOffset, input.byteLength));
        } else if (input instanceof ArrayBuffer) {
          input = new TextDecoder().decode(new Uint8Array(input));
        } else {
          throw new TypeError('Bun.XML.parse expects a string or ArrayBufferView');
        }
      }
      const attrPrefix = (options && typeof options.attributePrefix === 'string') ? options.attributePrefix : '@';
      const textNodeName = (options && typeof options.textNodeName === 'string') ? options.textNodeName : '#text';
      const ignoreAttrs = Boolean(options && options.ignoreAttributes);
      const len = input.length;
      let pos = 0;

      function skipWs() {
        while (pos < len && (input[pos] === ' ' || input[pos] === '\t' || input[pos] === '\n' || input[pos] === '\r')) pos++;
      }
      function readName() {
        const start = pos;
        while (pos < len && !/[\s/>=?"']/.test(input[pos])) pos++;
        return input.slice(start, pos);
      }
      function parseAttrs() {
        const attrs = {};
        let count = 0;
        while (pos < len) {
          skipWs();
          if (pos >= len || input[pos] === '>' || input[pos] === '/') break;
          const name = readName();
          if (!name) break;
          skipWs();
          let val = true;
          if (input[pos] === '=') {
            pos++;
            skipWs();
            const q = input[pos];
            if (q === '"' || q === "'") {
              pos++;
              const vStart = pos;
              while (pos < len && input[pos] !== q) pos++;
              val = unescapeXml(input.slice(vStart, pos));
              if (input[pos] === q) pos++;
            } else {
              const vStart = pos;
              while (pos < len && !/[\s/>]/.test(input[pos])) pos++;
              val = unescapeXml(input.slice(vStart, pos));
            }
          }
          if (!ignoreAttrs) {
            attrs[attrPrefix + name] = val;
            count++;
          }
        }
        return { attrs, count };
      }
      function addChild(obj, key, val) {
        if (Object.prototype.hasOwnProperty.call(obj, key)) {
          if (Array.isArray(obj[key])) obj[key].push(val);
          else obj[key] = [obj[key], val];
        } else {
          obj[key] = val;
        }
      }
      function parseChildren(parentTag) {
        const obj = {};
        let childCount = 0;
        let textParts = '';
        while (pos < len) {
          const lt = input.indexOf('<', pos);
          if (lt === -1) {
            textParts += unescapeXml(input.slice(pos));
            pos = len;
            break;
          }
          if (lt > pos) {
            textParts += unescapeXml(input.slice(pos, lt));
            pos = lt;
          }
          if (input.startsWith('<!--', pos)) {
            const end = input.indexOf('-->', pos + 4);
            pos = end === -1 ? len : end + 3;
            continue;
          }
          if (input.startsWith('<![CDATA[', pos)) {
            const end = input.indexOf(']]>', pos + 9);
            if (end === -1) {
              textParts += input.slice(pos + 9);
              pos = len;
            } else {
              textParts += input.slice(pos + 9, end);
              pos = end + 3;
            }
            continue;
          }
          if (input.startsWith('<?', pos)) {
            const end = input.indexOf('?>', pos + 2);
            pos = end === -1 ? len : end + 2;
            continue;
          }
          if (input.startsWith('<!', pos)) {
            const end = input.indexOf('>', pos + 2);
            pos = end === -1 ? len : end + 1;
            continue;
          }
          if (input.startsWith('</', pos)) {
            pos += 2;
            const closeName = readName();
            skipWs();
            if (input[pos] === '>') pos++;
            if (parentTag !== null && closeName !== parentTag) {
              throw new SyntaxError(`Mismatched closing tag </${closeName}> for <${parentTag}>`);
            }
            return { obj, childCount, text: textParts };
          }
          pos++; // consume '<'
          const tag = readName();
          if (!tag) throw new SyntaxError('Invalid XML tag name');
          const { attrs, count: attrCount } = parseAttrs();
          let selfClosing = false;
          if (input[pos] === '/') {
            selfClosing = true;
            pos++;
          }
          if (input[pos] === '>') pos++;
          else throw new SyntaxError(`Expected '>' after <${tag}>`);
          let value;
          if (selfClosing) {
            value = attrCount > 0 ? attrs : '';
          } else {
            const inner = parseChildren(tag);
            const trimmed = inner.text.trim();
            if (inner.childCount === 0 && attrCount === 0) {
              value = inner.text;
            } else {
              value = Object.assign({}, attrs, inner.obj);
              if (trimmed.length > 0) value[textNodeName] = inner.text;
            }
          }
          addChild(obj, tag, value);
          childCount++;
        }
        if (parentTag !== null) {
          throw new SyntaxError(`Unclosed XML tag <${parentTag}>`);
        }
        return { obj, childCount, text: textParts };
      }
      return parseChildren(null).obj;
    }
    function xmlStringify(value, options) {
      const attrPrefix = (options && typeof options.attributePrefix === 'string') ? options.attributePrefix : '@';
      const textNodeName = (options && typeof options.textNodeName === 'string') ? options.textNodeName : '#text';
      function renderNode(tag, val) {
        if (val === null || val === undefined) return `<${tag}/>`;
        if (Array.isArray(val)) return val.map((item) => renderNode(tag, item)).join('');
        if (typeof val !== 'object') return `<${tag}>${escapeXmlText(val)}</${tag}>`;
        let attrsStr = '';
        let inner = '';
        for (const k of Object.keys(val)) {
          const v = val[k];
          if (attrPrefix && k.startsWith(attrPrefix)) {
            attrsStr += ` ${k.slice(attrPrefix.length)}="${escapeXmlAttr(v)}"`;
          } else if (k === textNodeName) {
            inner += escapeXmlText(v);
          } else {
            inner += renderNode(k, v);
          }
        }
        if (inner.length === 0) return `<${tag}${attrsStr}/>`;
        return `<${tag}${attrsStr}>${inner}</${tag}>`;
      }
      if (!value || typeof value !== 'object' || Array.isArray(value)) {
        throw new TypeError('Bun.XML.stringify expects a plain object');
      }
      let out = '';
      for (const k of Object.keys(value)) out += renderNode(k, value[k]);
      return out;
    }
    bunApi.XML = { parse: xmlParse, stringify: xmlStringify };
  }

  // Bun.mmap(path, options?)
  if (typeof bunApi.mmap !== 'function') {
    bunApi.mmap = function mmap(filePath, options) {
      let target = filePath;
      if (target instanceof Uint8Array) target = new TextDecoder().decode(target);
      if (typeof target !== 'string' || !target) {
        throw new TypeError('Bun.mmap requires a non-empty file path');
      }
      const raw = fs.readFileSync(target);
      const u8 = new Uint8Array(raw.buffer, raw.byteOffset, raw.byteLength);
      if (!options || typeof options !== 'object') return u8;
      const offset = Number(options.offset) || 0;
      if (offset < 0 || offset > u8.byteLength) {
        throw new RangeError(`mmap offset ${offset} out of range [0, ${u8.byteLength}]`);
      }
      const size = options.size !== undefined ? Number(options.size) : (u8.byteLength - offset);
      if (size < 0 || offset + size > u8.byteLength) {
        throw new RangeError(`mmap size ${size} out of range`);
      }
      return u8.subarray(offset, offset + size);
    };
  }

  // Bun.openInEditor(path, options?)
  if (typeof bunApi.openInEditor !== 'function') {
    bunApi.openInEditor = function openInEditor(filePath, options) {
      const target = String(filePath || '');
      if (!target) return;
      const editor = (options && options.editor)
        || (typeof process !== 'undefined' && process.env && (process.env.VISUAL || process.env.EDITOR))
        || 'code';
      const args = [];
      if (options && options.line !== undefined) {
        const loc = options.column !== undefined ? `${target}:${options.line}:${options.column}` : `${target}:${options.line}`;
        if (editor === 'code' || editor.endsWith('/code')) args.push('--goto', loc);
        else args.push(target);
      } else {
        args.push(target);
      }
      try {
        if (childProcess && typeof childProcess.spawn === 'function') {
          const child = childProcess.spawn(editor, args, { stdio: 'ignore', detached: true });
          if (child && typeof child.unref === 'function') child.unref();
        }
      } catch {}
    };
  }

  // Bun.plugin(plugin) + Bun.plugin.clearAll()
  if (typeof bunApi.plugin !== 'function') {
    const registeredPlugins = [];
    const registeredOnLoad = [];
    const registeredOnResolve = [];
    globalThis.__home_bun_plugins = {
      plugins: registeredPlugins,
      onLoad: registeredOnLoad,
      onResolve: registeredOnResolve,
    };
    const bunPlugin = function plugin(def) {
      if (!def || typeof def !== 'object' || typeof def.setup !== 'function') {
        throw new TypeError('Bun.plugin expects an object with a setup(builder) function');
      }
      const builder = {
        config: {},
        onLoad(constraints, callback) {
          if (!constraints || !(constraints.filter instanceof RegExp) || typeof callback !== 'function') {
            throw new TypeError('onLoad requires { filter: RegExp } and a callback function');
          }
          registeredOnLoad.push({ filter: constraints.filter, namespace: constraints.namespace || 'file', callback });
        },
        onResolve(constraints, callback) {
          if (!constraints || !(constraints.filter instanceof RegExp) || typeof callback !== 'function') {
            throw new TypeError('onResolve requires { filter: RegExp } and a callback function');
          }
          registeredOnResolve.push({ filter: constraints.filter, namespace: constraints.namespace || 'file', callback });
        },
        module(specifier, callback) {
          if (typeof specifier !== 'string' || typeof callback !== 'function') {
            throw new TypeError('builder.module requires a specifier string and callback');
          }
          registeredOnLoad.push({ filter: new RegExp('^' + specifier.replace(/[.*+?^${}()|[\]\\]/g, '\\$&') + '$'), namespace: 'virtual', callback });
        },
      };
      registeredPlugins.push(def);
      return def.setup(builder);
    };
    bunPlugin.clearAll = function clearAll() {
      registeredPlugins.length = 0;
      registeredOnLoad.length = 0;
      registeredOnResolve.length = 0;
    };
    bunApi.plugin = bunPlugin;
  }

  // Global bundler diagnostic classes: BuildMessage, ResolveMessage, BuildError, ResolveError
  if (typeof globalThis.BuildMessage !== 'function') {
    class BuildMessage {
      constructor(message = '', opts = {}) {
        this.name = 'BuildMessage';
        this.message = String(message);
        this.level = opts.level || 'error';
        this.position = opts.position || null;
        this.notes = Array.isArray(opts.notes) ? opts.notes : [];
      }
      get line() { return this.position && typeof this.position.line === 'number' ? this.position.line : 0; }
      get column() { return this.position && typeof this.position.column === 'number' ? this.position.column : 0; }
      toJSON() {
        return {
          name: this.name,
          message: this.message,
          level: this.level,
          position: this.position,
          notes: this.notes,
        };
      }
      toString() { return `${this.name}: ${this.message}`; }
    }
    globalThis.BuildMessage = BuildMessage;
  }
  if (typeof globalThis.ResolveMessage !== 'function') {
    class ResolveMessage {
      constructor(message = '', opts = {}) {
        this.name = 'ResolveMessage';
        this.message = String(message);
        this.code = opts.code || 'RESOLVE_ERROR';
        this.level = opts.level || 'error';
        this.position = opts.position || null;
        this.referrer = opts.referrer || '';
        this.specifier = opts.specifier || '';
        this.importKind = opts.importKind || 'import-statement';
        this.requireStack = Array.isArray(opts.requireStack) ? opts.requireStack : [];
        this.stack = opts.stack || `${this.name}: ${this.message}`;
      }
      get line() { return this.position && typeof this.position.line === 'number' ? this.position.line : 0; }
      get column() { return this.position && typeof this.position.column === 'number' ? this.position.column : 0; }
      toJSON() {
        return {
          name: this.name,
          message: this.message,
          code: this.code,
          level: this.level,
          position: this.position,
          referrer: this.referrer,
          specifier: this.specifier,
          importKind: this.importKind,
        };
      }
      toString() { return `${this.name}: ${this.message}`; }
    }
    globalThis.ResolveMessage = ResolveMessage;
  }
  if (typeof globalThis.BuildError !== 'function') {
    class BuildError extends Error {
      constructor(message = '', opts = {}) {
        super(String(message));
        this.name = 'BuildError';
        this.position = opts.position || null;
        this.level = opts.level || 'error';
      }
    }
    globalThis.BuildError = BuildError;
  }
  if (typeof globalThis.ResolveError !== 'function') {
    class ResolveError extends Error {
      constructor(message = '', opts = {}) {
        super(String(message));
        this.name = 'ResolveError';
        this.code = opts.code || 'RESOLVE_ERROR';
        this.referrer = opts.referrer || '';
        this.specifier = opts.specifier || '';
        this.position = opts.position || null;
      }
    }
    globalThis.ResolveError = ResolveError;
  }

  // Bun.FetchSession (reusable HTTP session with base headers and cookie persistence)
  if (typeof bunApi.FetchSession !== 'function') {
    class FetchSession {
      constructor(options) {
        const opts = (options && typeof options === 'object') ? options : {};
        this._baseURL = typeof opts.baseURL === 'string' ? opts.baseURL : '';
        this._defaultHeaders = opts.headers ? new Headers(opts.headers) : null;
        this._cookies = new Map();
        this._closed = false;
      }
      async fetch(input, init) {
        let target = input;
        if (typeof target === 'string' && this._baseURL && !/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(target)) {
          target = new URL(target, this._baseURL).href;
        }
        const mergedInit = init ? Object.assign({}, init) : {};
        const headers = new Headers(this._defaultHeaders || undefined);
        if (mergedInit.headers) {
          const extra = new Headers(mergedInit.headers);
          extra.forEach((v, k) => headers.set(k, v));
        }
        if (this._cookies.size > 0 && !headers.has('cookie')) {
          const pairs = [];
          for (const [k, v] of this._cookies) pairs.push(`${k}=${v}`);
          headers.set('cookie', pairs.join('; '));
        }
        mergedInit.headers = headers;
        const res = await bunApi.fetch(target, mergedInit);
        try {
          const setCookies = typeof res.headers.getSetCookie === 'function'
            ? res.headers.getSetCookie()
            : (res.headers.get('set-cookie') ? [res.headers.get('set-cookie')] : []);
          for (const sc of setCookies) {
            const first = String(sc).split(';')[0];
            const eq = first.indexOf('=');
            if (eq > 0) this._cookies.set(first.slice(0, eq).trim(), first.slice(eq + 1).trim());
          }
        } catch {}
        return res;
      }
      async close() {
        this._closed = true;
        this._cookies.clear();
      }
    }
    bunApi.FetchSession = FetchSession;
  }

  // Bun.ModuleGraph (in-memory / virtual module graph loader)
  if (typeof bunApi.ModuleGraph !== 'function') {
    class ModuleGraph {
      constructor(options) {
        this._files = new Map();
        this._cache = new Map();
        this._disposed = false;
        if (options && typeof options === 'object') {
          const fileMap = (options.files && typeof options.files === 'object') ? options.files : options;
          for (const [k, v] of Object.entries(fileMap)) {
            if (typeof v === 'string') this._files.set(k, v);
          }
        }
      }
      async import(specifier) {
        if (this._disposed) throw new Error('ModuleGraph has been disposed');
        const key = String(specifier);
        if (this._cache.has(key)) return this._cache.get(key);
        let source = this._files.get(key);
        if (source === undefined && key.startsWith('./')) source = this._files.get(key.slice(2));
        if (source === undefined && !key.startsWith('./')) source = this._files.get('./' + key);
        if (source === undefined) {
          throw new globalThis.ResolveMessage(`Cannot find module '${key}'`, { specifier: key });
        }
        const exportsObj = {};
        const moduleObj = { exports: exportsObj };
        const transformed = source
          .replace(/\bexport\s+default\s+/g, 'module.exports.default = ')
          .replace(/\bexport\s+(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=/g, 'const $1 = exports.$1 =')
          .replace(/\bexport\s+function\s+([A-Za-z_$][\w$]*)\s*\(/g, 'exports.$1 = function $1(');
        const fn = new Function('exports', 'module', 'require', transformed);
        const localReq = (req) => {
          if (this._cache.has(req)) return this._cache.get(req);
          if (typeof globalThis.require === 'function') return globalThis.require(req);
          throw new Error(`Cannot resolve '${req}' inside ModuleGraph`);
        };
        fn(exportsObj, moduleObj, localReq);
        const ns = Object.assign(Object.create(null), moduleObj.exports);
        this._cache.set(key, ns);
        return ns;
      }
      async run(specifier) {
        if (specifier !== undefined) return await this.import(specifier);
        const firstKey = this._files.keys().next().value;
        if (firstKey === undefined) return undefined;
        return await this.import(firstKey);
      }
      dispose() {
        this._disposed = true;
        this._files.clear();
        this._cache.clear();
      }
    }
    bunApi.ModuleGraph = ModuleGraph;
  }

  // Web console prompt globals: alert, confirm, prompt, postMessage
  function readPromptLine(label) {
    if (typeof process !== 'undefined' && process.stdout && typeof process.stdout.write === 'function') {
      process.stdout.write(label);
    }
    try {
      const buf = Buffer.alloc(1);
      const bytes = [];
      while (true) {
        let n = 0;
        try { n = fs.readSync(0, buf, 0, 1, null); } catch { break; }
        if (n <= 0) {
          if (bytes.length === 0) return null;
          break;
        }
        if (buf[0] === 0x0a) break;
        if (buf[0] !== 0x0d) bytes.push(buf[0]);
      }
      return Buffer.from(bytes).toString('utf8');
    } catch {
      return null;
    }
  }
  if (typeof globalThis.alert !== 'function') {
    globalThis.alert = function alert(message) {
      const text = message !== undefined ? String(message) : 'Alert';
      readPromptLine(`${text} [Enter] `);
    };
  }
  if (typeof globalThis.confirm !== 'function') {
    globalThis.confirm = function confirm(message) {
      const text = message !== undefined ? String(message) : 'Confirm';
      const line = readPromptLine(`${text} [y/N] `);
      if (line === null) return false;
      const trimmed = line.trim().toLowerCase();
      return trimmed === 'y' || trimmed === 'yes';
    };
  }
  if (typeof globalThis.prompt !== 'function') {
    globalThis.prompt = function prompt(message, defaultValue) {
      const text = message !== undefined ? String(message) : 'Prompt';
      const suffix = defaultValue !== undefined ? ` [${String(defaultValue)}]` : '';
      const line = readPromptLine(`${text}${suffix} `);
      if (line === null) return null;
      if (line.length === 0 && defaultValue !== undefined) return String(defaultValue);
      return line;
    };
  }
  if (typeof globalThis.postMessage !== 'function') {
    globalThis.postMessage = function postMessage(message) {
      let cloned = message;
      try { if (typeof globalThis.structuredClone === 'function') cloned = globalThis.structuredClone(message); } catch {}
      queueMicrotask(() => {
        const ev = typeof globalThis.MessageEvent === 'function'
          ? new globalThis.MessageEvent('message', { data: cloned })
          : { type: 'message', data: cloned };
        if (typeof globalThis.dispatchEvent === 'function') {
          try { globalThis.dispatchEvent(ev); } catch {}
        }
        if (typeof globalThis.onmessage === 'function') {
          try { globalThis.onmessage(ev); } catch {}
        }
      });
    };
  }
};
