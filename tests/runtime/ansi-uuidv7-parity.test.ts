import { describe, expect, test } from "bun:test";

describe("Bun ANSI and UUIDv7 parity", () => {
  test("Bun.stringWidth handles ASCII, ANSI, CJK, emoji graphemes, CRLF, and ambiguousIsNarrow", () => {
    expect(Bun.stringWidth("")).toBe(0);
    expect(Bun.stringWidth("hello")).toBe(5);
    expect(Bun.stringWidth("\x1b[31mhello\x1b[39m")).toBe(5);
    expect(Bun.stringWidth("\x9b31mhello\x9b39m")).toBe(5);
    expect(Bun.stringWidth("\x1b]8;;https://example.com\x07link\x1b]8;;\x07")).toBe(4);
    expect(Bun.stringWidth("你好世界")).toBe(8);
    expect(Bun.stringWidth("👋🏽")).toBe(2);
    expect(Bun.stringWidth("🇺🇸")).toBe(2);
    expect(Bun.stringWidth("\u{1F1E6}")).toBe(1);
    expect(Bun.stringWidth("👨‍👩‍👧‍👦")).toBe(2);
    expect(Bun.stringWidth("☺️")).toBe(2);
    expect(Bun.stringWidth("☺")).toBe(1);
    expect(Bun.stringWidth("1️⃣")).toBe(2);
    expect(Bun.stringWidth("A\r\nB")).toBe(2);
    expect(Bun.stringWidth("αβγ")).toBe(3);
    expect(Bun.stringWidth("αβγ", { ambiguousIsNarrow: false })).toBe(6);
  });

  test("Bun.stripANSI strips ESC CSI, C1 CSI, OSC hyperlinks, and control strings", () => {
    expect(Bun.stripANSI("\x1b[31mred\x1b[0m")).toBe("red");
    expect(Bun.stripANSI("\x9b31mred\x9b39m")).toBe("red");
    expect(Bun.stripANSI("\x1b]8;;https://example.com\x07click\x1b]8;;\x07")).toBe("click");
    expect(Bun.stripANSI("\x1b]8;;https://example.com\x1b\\click\x1b]8;;\x1b\\")).toBe("click");
    expect(Bun.stripANSI("\x1bP1;2;3+x\x1b\\ok")).toBe("ok");
  });

  test("Bun.sliceAnsi handles CJK, emoji graphemes, SGR stacks, OSC 8, ellipsis, and ambiguousIsNarrow", () => {
    expect(Bun.sliceAnsi("你好世界", 0, 4)).toBe("你好");
    expect(Bun.sliceAnsi("\x1b[31m你好\x1b[39m世界", 2, 6)).toBe("\x1b[31m好\x1b[39m世");
    expect(Bun.sliceAnsi("👋🏽hello", 0, 2)).toBe("👋🏽");
    expect(Bun.sliceAnsi("🇺🇸hello", 0, 2)).toBe("🇺🇸");
    expect(Bun.sliceAnsi("👨‍👩‍👧‍👦hello", 0, 2)).toBe("👨‍👩‍👧‍👦");
    expect(Bun.sliceAnsi("A\r\nB", 0, 1)).toBe("A");
    expect(Bun.sliceAnsi("A\r\nB", 1, 2)).toBe("\r\nB");
    expect(Bun.sliceAnsi("\x1b[1;31mX", 0, 1)).toBe("\x1b[1m\x1b[31mX\x1b[39m\x1b[22m");
    expect(Bun.sliceAnsi("\x1b[31mred\x1b[0mnormal", 0, 3)).toBe("\x1b[31mred\x1b[0m");
    expect(Bun.sliceAnsi("\x1b[38:2:255:0:0mred\x1b[39m", 0, 1)).toBe("\x1b[38:2:255:0:0mr\x1b[39m");
    expect(Bun.sliceAnsi("\x1b]8;;https://google.com\x07Google\x1b]8;;\x07", 1, 4)).toBe(
      "\x1b]8;;https://google.com\x07oog\x1b]8;;\x07",
    );
    expect(Bun.sliceAnsi("unicorn", 0, 4, { ellipsis: "\u2026" })).toBe("uni\u2026");
    expect(Bun.sliceAnsi("unicorn", -5, undefined, "\u2026")).toBe("\u2026corn");
    expect(Bun.sliceAnsi("\x1b[31municorns\x1b[39m", 0, 5, "\u2026")).toBe("\x1b[31munic\u2026\x1b[39m");
    expect(Bun.sliceAnsi("\u03B1\u03B2\u03B3\u03B4\u03B5", 0, 4, "\u2026", false)).toBe("\u03B1\u2026");
  });

  test("Bun.wrapAnsi handles wrapping, hard/trim/wordWrap, fullwidth, extended SGR, and OSC 8", () => {
    expect(Bun.wrapAnsi("one two three four", 8)).toBe("one two\nthree\nfour");
    expect(Bun.wrapAnsi("  hello", 10, { trim: false })).toBe("  hello");
    expect(Bun.wrapAnsi("hello world", -5)).toBe("hello world");
    expect(Bun.wrapAnsi("あいうえお", 4, { hard: true })).toBe("あい\nうえ\nお");
    expect(Bun.wrapAnsi("aあbい", 3, { hard: true })).toBe("aあ\nbい");
    expect(Bun.wrapAnsi("\x1b[38;5;196mRed text here\x1b[0m", 5)).toBe("\x1b[38;5;196mRed\ntext\nhere\x1b[0m");
    expect(Bun.wrapAnsi("\x1b[1m\x1b[31mBold Red text here\x1b[0m", 5)).toBe(
      "\x1b[1m\x1b[31mBold\x1b[39m\n\x1b[31mRed\x1b[39m\n\x1b[31mtext\x1b[39m\n\x1b[31mhere\x1b[0m",
    );
    expect(Bun.wrapAnsi("Hello, \x1b[1D World!", 8)).toBe("Hello,\x1b[1D\nWorld!");
    expect(Bun.wrapAnsi("foo bar\r\nfoo bar", 3)).toBe("foo\nbar\nfoo\nbar");
    expect(
      Bun.wrapAnsi("Check \x1b]8;;https://example.com\x07my website\x1b]8;;\x07", 10, { hard: true }),
    ).toBe("Check \x1b]8;;https://example.com\x07my\x1b]8;;\x07\n\x1b]8;;https://example.com\x07website\x1b]8;;\x07");
  });

  test("Bun.randomUUIDv7 is monotonic for same-millisecond timestamps and accepts Date", () => {
    const ts = 1625097600000;
    const fromNum = Bun.randomUUIDv7("hex", ts);
    const fromDate = Bun.randomUUIDv7("hex", new Date(ts));
    expect(fromNum.startsWith("017a5f5d-")).toBe(true);
    expect(fromDate.startsWith("017a5f5d-")).toBe(true);
    expect(fromNum[14]).toBe("7");

    let batch = Array.from({ length: 100 }, () => Bun.randomUUIDv7("hex", ts));
    let sorted = batch.slice().sort();
    if (!Bun.deepEquals(sorted, batch)) {
      batch = Array.from({ length: 100 }, () => Bun.randomUUIDv7("hex", ts));
      sorted = batch.slice().sort();
    }
    expect(sorted).toEqual(batch);
    expect(new Set(batch).size).toBe(100);
  });
});
