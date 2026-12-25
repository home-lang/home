// The difference between two texts as `home test` shows it: a port of Bun's
// test_runner/diff/printDiff.zig and of the parts it uses of
// diff_match_patch.zig (MIT, diffz authors, after Google's diff-match-patch).
globalThis.__home_tool_text_diff_factory = function(host) {
  'use strict';
  const DELETE = -1, EQUAL = 0, INSERT = 1;
  const monotonic = host.now;

  // ---- diff-match-patch ----
  // A text is a string whose UTF-16 units are compared; lines are mapped to units.
  function commonPrefix(a, b) {
    const length = Math.min(a.length, b.length);
    let i = 0;
    while (i < length && a.charCodeAt(i) === b.charCodeAt(i)) i++;
    return i;
  }
  function commonSuffix(a, b) {
    const length = Math.min(a.length, b.length);
    let i = 1;
    while (i <= length && a.charCodeAt(a.length - i) === b.charCodeAt(b.length - i)) i++;
    return i - 1;
  }

  function compare(a, b, checkLines, deadline) {
    if (a === b) return a === '' ? [] : [[EQUAL, a]];
    const start = commonPrefix(a, b);
    const prefix = a.slice(0, start);
    a = a.slice(start);
    b = b.slice(start);
    const end = commonSuffix(a, b);
    const suffix = a.slice(a.length - end);
    a = a.slice(0, a.length - end);
    b = b.slice(0, b.length - end);
    const diffs = compute(a, b, checkLines, deadline);
    if (prefix) diffs.unshift([EQUAL, prefix]);
    if (suffix) diffs.push([EQUAL, suffix]);
    cleanupMerge(diffs);
    return diffs;
  }

  function compute(a, b, checkLines, deadline) {
    if (a === '') return [[INSERT, b]];
    if (b === '') return [[DELETE, a]];
    const long = a.length > b.length ? a : b;
    const short = a.length > b.length ? b : a;
    const index = long.indexOf(short);
    if (index !== -1) {
      const op = a.length > b.length ? DELETE : INSERT;
      return [[op, long.slice(0, index)], [EQUAL, short], [op, long.slice(index + short.length)]];
    }
    if (short.length === 1) return [[DELETE, a], [INSERT, b]];
    const half = halfMatch(a, b);
    if (half) {
      const [prefixA, suffixA, prefixB, suffixB, middle] = half;
      return compare(prefixA, prefixB, checkLines, deadline)
        .concat([[EQUAL, middle]], compare(suffixA, suffixB, checkLines, deadline));
    }
    if (checkLines && a.length > 100 && b.length > 100) return compareLines(a, b, deadline);
    return bisect(a, b, deadline);
  }

  function compareLines(a, b, deadline) {
    const { first, second, lines } = linesToUnits(a, b);
    const diffs = unitsToLines(compare(first, second, false, deadline), lines);
    cleanupSemantic(diffs);
    // Compare replaced blocks again, unit by unit.
    diffs.push([EQUAL, '']);
    let deletes = 0, inserts = 0, deleted = '', inserted = '';
    for (let at = 0; at < diffs.length; at++) {
      const [op, text] = diffs[at];
      if (op === INSERT) { inserts++; inserted += text; }
      else if (op === DELETE) { deletes++; deleted += text; }
      else {
        if (deletes >= 1 && inserts >= 1) {
          const from = at - deletes - inserts;
          const inner = compare(deleted, inserted, false, deadline);
          diffs.splice(from, deletes + inserts, ...inner);
          at = from + inner.length;
        }
        deletes = inserts = 0;
        deleted = inserted = '';
      }
    }
    diffs.pop();
    return diffs;
  }

  /** Every distinct line becomes one unit. */
  function linesToUnits(a, b) {
    const lines = [''];
    const units = new Map();
    const encode = (text, limit) => {
      let out = '', at = 0;
      while (at < text.length) {
        let end = text.indexOf('\n', at);
        if (end === -1) end = text.length - 1;
        let line = text.slice(at, end + 1);
        let unit = units.get(line);
        if (unit === undefined) {
          if (lines.length === limit) {
            // No unit is left: the rest counts as one line.
            line = text.slice(at);
            end = text.length;
          }
          lines.push(line);
          unit = lines.length - 1;
          units.set(line, unit);
        }
        out += String.fromCharCode(unit);
        at = end + 1;
      }
      return out;
    };
    return { first: encode(a, 40000), second: encode(b, 65535), lines };
  }
  function unitsToLines(diffs, lines) {
    return diffs.map(([op, units]) => {
      let text = '';
      for (let i = 0; i < units.length; i++) text += lines[units.charCodeAt(i)];
      return [op, text];
    });
  }

  function bisect(a, b, deadline) {
    const max = Math.ceil((a.length + b.length) / 2);
    const size = 2 * max;
    const v1 = new Array(size).fill(-1), v2 = new Array(size).fill(-1);
    v1[max + 1] = 0;
    v2[max + 1] = 0;
    const delta = a.length - b.length;
    const front = delta % 2 !== 0;
    let k1start = 0, k1end = 0, k2start = 0, k2end = 0;
    for (let d = 0; d < max; d++) {
      if (monotonic() > deadline) break;
      for (let k1 = -d + k1start; k1 <= d - k1end; k1 += 2) {
        const at = max + k1;
        let x1 = k1 === -d || (k1 !== d && v1[at - 1] < v1[at + 1]) ? v1[at + 1] : v1[at - 1] + 1;
        let y1 = x1 - k1;
        while (x1 < a.length && y1 < b.length && a.charCodeAt(x1) === b.charCodeAt(y1)) { x1++; y1++; }
        v1[at] = x1;
        if (x1 > a.length) k1end += 2;
        else if (y1 > b.length) k1start += 2;
        else if (front) {
          const other = max + delta - k1;
          if (other >= 0 && other < size && v2[other] !== -1 && x1 >= a.length - v2[other]) return split(a, b, x1, y1, deadline);
        }
      }
      for (let k2 = -d + k2start; k2 <= d - k2end; k2 += 2) {
        const at = max + k2;
        let x2 = k2 === -d || (k2 !== d && v2[at - 1] < v2[at + 1]) ? v2[at + 1] : v2[at - 1] + 1;
        let y2 = x2 - k2;
        while (x2 < a.length && y2 < b.length && a.charCodeAt(a.length - x2 - 1) === b.charCodeAt(b.length - y2 - 1)) { x2++; y2++; }
        v2[at] = x2;
        if (x2 > a.length) k2end += 2;
        else if (y2 > b.length) k2start += 2;
        else if (!front) {
          const other = max + delta - k2;
          if (other >= 0 && other < size && v1[other] !== -1) {
            const x1 = v1[other];
            const y1 = max + x1 - other;
            if (x1 >= a.length - x2) return split(a, b, x1, y1, deadline);
          }
        }
      }
    }
    return [[DELETE, a], [INSERT, b]];
  }
  const split = (a, b, x, y, deadline) => compare(a.slice(0, x), b.slice(0, y), false, deadline)
    .concat(compare(a.slice(x), b.slice(y), false, deadline));

  function halfMatch(a, b) {
    const long = a.length > b.length ? a : b;
    const short = a.length > b.length ? b : a;
    if (long.length < 4 || short.length * 2 < long.length) return null;
    const seeded = i => {
      const seed = long.slice(i, i + Math.floor(long.length / 4));
      let best = '', found = null;
      for (let j = short.indexOf(seed); j !== -1; j = short.indexOf(seed, j + 1)) {
        const prefix = commonPrefix(long.slice(i), short.slice(j));
        const suffix = commonSuffix(long.slice(0, i), short.slice(0, j));
        if (best.length < suffix + prefix) {
          best = short.slice(j - suffix, j) + short.slice(j, j + prefix);
          found = [long.slice(0, i - suffix), long.slice(i + prefix), short.slice(0, j - suffix), short.slice(j + prefix)];
        }
      }
      return best.length * 2 >= long.length ? [...found, best] : null;
    };
    const first = seeded(Math.ceil(long.length / 4));
    const second = seeded(Math.ceil(long.length / 2));
    if (!first && !second) return null;
    const half = !second ? first : !first ? second : first[4].length > second[4].length ? first : second;
    return a.length > b.length ? half : [half[2], half[3], half[0], half[1], half[4]];
  }

  function cleanupMerge(diffs) {
    diffs.push([EQUAL, '']);
    let at = 0, deletes = 0, inserts = 0, deleted = '', inserted = '';
    while (at < diffs.length) {
      const [op, text] = diffs[at];
      if (op === INSERT) { inserts++; inserted += text; at++; continue; }
      if (op === DELETE) { deletes++; deleted += text; at++; continue; }
      if (deletes + inserts > 1) {
        if (deletes !== 0 && inserts !== 0) {
          let shared = commonPrefix(inserted, deleted);
          if (shared !== 0) {
            const before = at - deletes - inserts - 1;
            if (before >= 0 && diffs[before][0] === EQUAL) diffs[before][1] += inserted.slice(0, shared);
            else {
              diffs.unshift([EQUAL, inserted.slice(0, shared)]);
              at++;
            }
            inserted = inserted.slice(shared);
            deleted = deleted.slice(shared);
          }
          shared = commonSuffix(inserted, deleted);
          if (shared !== 0) {
            diffs[at][1] = inserted.slice(inserted.length - shared) + diffs[at][1];
            inserted = inserted.slice(0, inserted.length - shared);
            deleted = deleted.slice(0, deleted.length - shared);
          }
        }
        at -= deletes + inserts;
        diffs.splice(at, deletes + inserts);
        if (deleted) diffs.splice(at++, 0, [DELETE, deleted]);
        if (inserted) diffs.splice(at++, 0, [INSERT, inserted]);
        at++;
      } else if (at !== 0 && diffs[at - 1][0] === EQUAL) {
        diffs[at - 1][1] += diffs[at][1];
        diffs.splice(at, 1);
      } else at++;
      deletes = inserts = 0;
      deleted = inserted = '';
    }
    if (diffs[diffs.length - 1][1] === '') diffs.pop();
    // A single edit between two equalities may slide over one of them.
    let changed = false;
    for (at = 1; at < diffs.length - 1; at++) {
      const before = diffs[at - 1], edit = diffs[at], after = diffs[at + 1];
      if (before[0] !== EQUAL || after[0] !== EQUAL) continue;
      if (edit[1].endsWith(before[1])) {
        if (before[1] !== '') {
          edit[1] = before[1] + edit[1].slice(0, edit[1].length - before[1].length);
          after[1] = before[1] + after[1];
        }
        diffs.splice(at - 1, 1);
        changed = true;
      } else if (edit[1].startsWith(after[1])) {
        before[1] += after[1];
        edit[1] = edit[1].slice(after[1].length) + after[1];
        diffs.splice(at + 1, 1);
        changed = true;
      }
    }
    if (changed) cleanupMerge(diffs);
  }

  function cleanupSemantic(diffs) {
    let changed = false, last = null;
    const equalities = [];
    let insertedBefore = 0, deletedBefore = 0, insertedAfter = 0, deletedAfter = 0;
    for (let at = 0; at < diffs.length; at++) {
      const [op, text] = diffs[at];
      if (op === EQUAL) {
        equalities.push(at);
        insertedBefore = insertedAfter;
        deletedBefore = deletedAfter;
        insertedAfter = deletedAfter = 0;
        last = text;
        continue;
      }
      if (op === INSERT) insertedAfter += text.length;
      else deletedAfter += text.length;
      // An equality no longer than the edits around it is not worth showing.
      if (last && last.length <= Math.max(insertedBefore, deletedBefore) && last.length <= Math.max(insertedAfter, deletedAfter)) {
        const from = equalities[equalities.length - 1];
        diffs.splice(from, 0, [DELETE, last]);
        diffs[from + 1][0] = INSERT;
        equalities.pop();
        equalities.pop();
        at = equalities.length > 0 ? equalities[equalities.length - 1] : -1;
        insertedBefore = deletedBefore = insertedAfter = deletedAfter = 0;
        last = null;
        changed = true;
      }
    }
    if (changed) cleanupMerge(diffs);
    alignEdits(diffs);
    // Overlaps between deletions and insertions become equalities.
    for (let at = 1; at < diffs.length; at++) {
      if (diffs[at - 1][0] !== DELETE || diffs[at][0] !== INSERT) continue;
      const deletion = diffs[at - 1][1], insertion = diffs[at][1];
      const forward = commonOverlap(deletion, insertion);
      const backward = commonOverlap(insertion, deletion);
      if (forward >= backward) {
        if (forward >= deletion.length / 2 || forward >= insertion.length / 2) {
          diffs.splice(at, 0, [EQUAL, insertion.slice(0, forward)]);
          diffs[at - 1][1] = deletion.slice(0, deletion.length - forward);
          diffs[at + 1][1] = insertion.slice(forward);
          at++;
        }
      } else if (backward >= deletion.length / 2 || backward >= insertion.length / 2) {
        diffs.splice(at, 0, [EQUAL, deletion.slice(0, backward)]);
        diffs[at - 1] = [INSERT, insertion.slice(0, insertion.length - backward)];
        diffs[at + 1] = [DELETE, deletion.slice(backward)];
        at++;
      }
      at++;
    }
  }
  function commonOverlap(a, b) {
    if (a === '' || b === '') return 0;
    if (a.length > b.length) a = a.slice(a.length - b.length);
    else if (a.length < b.length) b = b.slice(0, a.length);
    if (a === b) return a.length;
    let best = 0, length = 1;
    for (;;) {
      const found = b.indexOf(a.slice(a.length - length));
      if (found === -1) return best;
      length += found;
      if (found === 0 || a.slice(a.length - length) === b.slice(0, length)) best = length++;
    }
  }
  /** Moves edits surrounded by equalities to the nearest word or line boundary. */
  function alignEdits(diffs) {
    for (let at = 1; at < diffs.length - 1; at++) {
      if (diffs[at - 1][0] !== EQUAL || diffs[at + 1][0] !== EQUAL) continue;
      let before = diffs[at - 1][1], edit = diffs[at][1], after = diffs[at + 1][1];
      const offset = commonSuffix(before, edit);
      if (offset) {
        const shared = edit.slice(edit.length - offset);
        before = before.slice(0, before.length - offset);
        edit = shared + edit.slice(0, edit.length - offset);
        after = shared + after;
      }
      let best = [before, edit, after];
      let bestScore = boundary(before, edit) + boundary(edit, after);
      while (edit !== '' && after !== '' && edit.charCodeAt(0) === after.charCodeAt(0)) {
        before += edit[0];
        edit = edit.slice(1) + after[0];
        after = after.slice(1);
        const score = boundary(before, edit) + boundary(edit, after);
        if (score >= bestScore) {
          bestScore = score;
          best = [before, edit, after];
        }
      }
      if (diffs[at - 1][1] === best[0]) continue;
      if (best[0]) diffs[at - 1][1] = best[0];
      else diffs.splice(--at, 1);
      diffs[at][1] = best[1];
      if (best[2]) diffs[at + 1][1] = best[2];
      else {
        diffs.splice(at + 1, 1);
        at--;
      }
    }
  }
  function boundary(one, two) {
    if (one === '' || two === '') return 6;
    const a = one[one.length - 1], b = two[0];
    const wordless = [!/[A-Za-z0-9]/.test(a), !/[A-Za-z0-9]/.test(b)];
    const space = [wordless[0] && /\s/.test(a), wordless[1] && /\s/.test(b)];
    // eslint-disable-next-line no-control-regex
    const line = [space[0] && /[\u0000-\u001f\u007f]/.test(a), space[1] && /[\u0000-\u001f\u007f]/.test(b)];
    if ((line[0] && /\n\r?\n$/.test(one)) || (line[1] && /^\r?\n\r?\n/.test(two))) return 5;
    if (line[0] || line[1]) return 4;
    if (wordless[0] && !space[0] && space[1]) return 3;
    if (space[0] || space[1]) return 2;
    return wordless[0] || wordless[1] ? 1 : 0;
  }

  // ---- Output ----
  const RED = '\x1b[31m', GREEN = '\x1b[32m', YELLOW = '\x1b[33m', INVERT = '\x1b[7m', DIM = '\x1b[2m', WHITE = '\x1b[97m', RESET = '\x1b[0m';
  const prefixes = {
    inserted: ['+ ', RED],
    removed: ['- ', GREEN],
    equal: ['  ', ''],
    received: ['Received: ', ''],
    expected: ['Expected: ', ''],
  };
  const styles = {
    inserted: [prefixes.inserted, RED],
    removed: [prefixes.removed, GREEN],
    equal: [prefixes.equal, DIM],
    insertedSpace: [prefixes.inserted, RED + INVERT],
    removedSpace: [prefixes.removed, GREEN + INVERT],
  };
  const countLines = text => {
    let count = 1;
    for (let at = text.indexOf('\n'); at !== -1; at = text.indexOf('\n', at + 1)) count++;
    return count;
  };
  const chomp = text => text.endsWith('\n') ? text.slice(0, -1) : text;
  // Bun counts bytes. Texts far from a limit need no exact count.
  const longer = (text, limit) => text.length > limit || (text.length * 3 > limit && host.byteLength(text) > limit);

  class Printer {
    out = '';
    constructor(colors, agent) {
      this.colors = colors;
      this.chunkOver = agent ? 0 : 2048;
      this.contextLines = agent ? 1 : 5;
      this.truncateOver = agent ? 1024 : 2048;
      this.truncateContext = agent ? 50 : 100;
    }
    color(text, code) { this.out += this.colors ? `${code}${text}${RESET}` : text; }
    prefix([text, code]) { this.color(text, code); }
    line(text, code) {
      if (!longer(text, this.truncateOver)) { this.color(text, code); return; }
      const [head, hidden, tail] = host.truncate(text, this.truncateContext);
      this.color(head, code);
      this.color(`... (${hidden} bytes truncated) ...`, WHITE);
      this.color(tail, code);
    }
    segment(text, [prefix, code]) {
      const lines = text.split('\n');
      this.line(lines[0], code);
      for (let i = 1; i < lines.length; i++) {
        this.out += '\n';
        this.prefix(prefix);
        this.line(lines[i], code);
      }
    }
    modified(removed, inserted, single) {
      const removedPrefix = single ? prefixes.expected : prefixes.removed;
      const insertedPrefix = single ? prefixes.received : prefixes.inserted;
      const parts = this.highlights(removed, inserted);
      const side = (prefix, text, op, style, spaceStyle) => {
        this.prefix(prefix);
        if (parts === null) this.segment(text, style);
        // eslint-disable-next-line no-control-regex
        else for (const [kind, part] of parts) {
          if (kind === op) this.segment(part, /^[\u0000-\u0020\u007f]*$/.test(part) ? spaceStyle : style);
          else if (kind === EQUAL) this.segment(part, style);
        }
      };
      side(removedPrefix, removed, DELETE, styles.removed, styles.removedSpace);
      this.out += '\n';
      side(insertedPrefix, inserted, INSERT, styles.inserted, styles.insertedSpace);
      if (!single) this.out += '\n';
    }
    /** What changed within a changed segment, or null when that is most of it. */
    highlights(removed, inserted) {
      // The parts only differ in color, and in where long lines are cut.
      if (!this.colors && !longer(removed, this.truncateOver) && !longer(inserted, this.truncateOver)) return null;
      const parts = compare(removed, inserted, true, monotonic() + 1000);
      cleanupSemantic(parts);
      let deletedLength = 0, insertedLength = 0;
      for (const [op, text] of parts) {
        if (op === DELETE) deletedLength += host.byteLength(text);
        else if (op === INSERT) insertedLength += host.byteLength(text);
        if (/[\ud800-\udbff](?![\udc00-\udfff])|(?<![\ud800-\udbff])[\udc00-\udfff]/.test(text)) return null;
      }
      const most = (length, text) => length > 10 && length > Math.floor(host.byteLength(text) / 3) * 2;
      return most(deletedLength, removed) || most(insertedLength, inserted) ? null : parts;
    }
    segments(expected, received) {
      const { first, second, lines } = linesToUnits(expected, received);
      const list = [];
      for (const [op, text] of unitsToLines(compare(first, second, false, monotonic() + 200), lines)) {
        const last = list[list.length - 1];
        if (op === EQUAL) list.push({ mode: 'equal', removed: text, inserted: text, skip: false });
        else if (op === DELETE) list.push({ mode: 'removed', removed: text, inserted: '', skip: false });
        else if (last && last.mode === 'removed') {
          last.inserted = text;
          last.mode = 'modified';
        } else list.push({ mode: 'inserted', removed: '', inserted: text, skip: false });
      }
      for (let i = 0; i < list.length - 1; i++) {
        list[i].removed = chomp(list[i].removed);
        list[i].inserted = chomp(list[i].inserted);
      }
      return longer(expected, this.chunkOver) || longer(received, this.chunkOver) ? this.chunked(list) : list;
    }
    /** Long texts only show the lines near a change. */
    chunked(list) {
      const split = list.flatMap(segment => segment.mode !== 'equal' ? [segment]
        : segment.removed.split('\n').map(line => ({ mode: 'equal', removed: line, inserted: line, skip: true })));
      split.forEach((segment, i) => {
        if (segment.mode === 'equal') return;
        const end = Math.min(i + this.contextLines, split.length - 1);
        for (let near = Math.max(i - this.contextLines, 0); near <= end; near++) split[near].skip = false;
      });
      return split;
    }
    diff(list) {
      for (const segment of list) {
        segment.removedLines = countLines(segment.removed);
        segment.insertedLines = countLines(segment.inserted);
      }
      const hasSkipped = list.some(segment => segment.skip);
      let removedAt = 1, insertedAt = 1, removedCount = 0, insertedCount = 0, wasSkipped = false;
      list.forEach((segment, i) => {
        if (!segment.skip && (wasSkipped || (hasSkipped && i === 0))) {
          let removedLines = 0, insertedLines = 0;
          for (let at = i; at < list.length && !list[at].skip; at++) {
            removedLines += list[at].removedLines;
            insertedLines += list[at].insertedLines;
          }
          this.color(`@@ -${removedAt},${removedLines} +${insertedAt},${insertedLines} @@`, YELLOW);
          this.out += '\n';
          wasSkipped = false;
        }
        if (segment.skip) wasSkipped = true;
        else if (segment.mode === 'modified') this.modified(segment.removed, segment.inserted, false);
        else {
          this.prefix(prefixes[segment.mode]);
          this.segment(segment.mode === 'inserted' ? segment.inserted : segment.removed, styles[segment.mode]);
          this.out += '\n';
        }
        if (segment.mode === 'removed' || segment.mode === 'modified') removedCount += segment.removedLines;
        if (segment.mode === 'inserted' || segment.mode === 'modified') insertedCount += segment.insertedLines;
        removedAt += segment.removedLines;
        insertedAt += segment.insertedLines;
      });
      this.out += '\n';
      this.color(`- Expected  - ${removedCount}`, GREEN);
      this.out += '\n';
      this.color(`+ Received  + ${insertedCount}`, RED);
    }
  }

  return {
    diff(expected, received, not = false) {
      const printer = new Printer(host.colors(), host.isAgent());
      if (not) {
        printer.out = 'Expected: not ';
        printer.color(expected, RED);
      } else if (!expected.includes('\n') && !received.includes('\n')) printer.modified(expected, received, true);
      else printer.diff(printer.segments(expected, received));
      return printer.out;
    },
  };
};
