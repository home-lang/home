import { describe, expect, test } from "bun:test";
import { monitorEventLoopDelay } from "node:perf_hooks";

describe("Bun.sleepSync, setInterval, and monitorEventLoopDelay parity", () => {
  test("Bun.sleepSync validates arguments matching Bun", () => {
    let missingErr: any = null;
    try {
      (Bun.sleepSync as any)();
    } catch (err) {
      missingErr = err;
    }
    expect(missingErr).toBeInstanceOf(TypeError);
    expect(missingErr.code).toBe("ERR_MISSING_ARGS");

    let negErr: any = null;
    try {
      Bun.sleepSync(-1);
    } catch (err) {
      negErr = err;
    }
    expect(negErr).toBeInstanceOf(TypeError);
    expect(negErr.code).toBe("ERR_INVALID_ARG_TYPE");
    expect(negErr.message).toBe("argument to sleepSync must not be negative, got -1");

    for (const bad of ["10", {}, null, undefined, true]) {
      let typeErr: any = null;
      try {
        Bun.sleepSync(bad as any);
      } catch (err) {
        typeErr = err;
      }
      expect(typeErr).toBeInstanceOf(TypeError);
      expect(typeErr.code).toBe("ERR_INVALID_ARG_TYPE");
    }

    expect(Bun.sleepSync(0)).toBeUndefined();
    expect(Bun.sleepSync(NaN)).toBeUndefined();
  });

  test("Bun.sleepSync sleeps accurately without busy-wait stalls", () => {
    const start = Date.now();
    Bun.sleepSync(40);
    const elapsed = Date.now() - start;
    expect(elapsed).toBeGreaterThanOrEqual(30);
    expect(elapsed).toBeLessThan(150);
  });

  test("setInterval excludes callback duration from the next tick", async () => {
    await new Promise<void>((resolve, reject) => {
      let cntr = 0;
      let first = 0;
      let immediateSawCntr = -1;
      const t = setInterval(() => {
        cntr++;
        if (cntr === 1) {
          Bun.sleepSync(100);
          setImmediate(() => {
            immediateSawCntr = cntr;
          });
          first = Date.now();
        } else if (cntr === 2) {
          const delta = Date.now() - first;
          clearInterval(t);
          clearInterval(t2);
          try {
            expect(immediateSawCntr).toBe(1);
            expect(delta).toBeLessThan(100);
            resolve();
          } catch (err) {
            reject(err);
          }
        }
      }, 100);
      const t2 = setInterval(() => {
        if (cntr === 2) clearInterval(t2);
      }, 100);
    });
  });

  test("monitorEventLoopDelay records positive min/max/mean/stddev and resets cleanly", async () => {
    const histogram = monitorEventLoopDelay({ resolution: 1 });
    expect(histogram.enable()).toBe(true);
    expect(histogram.enable()).toBe(false);

    await new Promise<void>((resolve) => {
      let remaining = 3;
      function spin() {
        Bun.sleepSync(30);
        if (--remaining > 0) {
          setTimeout(spin, 15);
        } else {
          resolve();
        }
      }
      spin();
    });

    expect(histogram.disable()).toBe(true);
    expect(histogram.disable()).toBe(false);

    expect(histogram.min).toBeGreaterThan(0);
    expect(histogram.max).toBeGreaterThanOrEqual(histogram.min);
    expect(histogram.mean).toBeGreaterThan(0);
    expect(histogram.stddev).toBeGreaterThanOrEqual(0);
    expect(histogram.percentiles.size).toBeGreaterThan(0);
    expect(histogram.percentile(50)).toBeGreaterThanOrEqual(0);
    expect(histogram.percentile(99)).toBeGreaterThanOrEqual(histogram.percentile(50));

    histogram.reset();
    expect(histogram.min).toBe(9223372036854776000);
    expect(histogram.max).toBe(0);
    expect(Number.isNaN(histogram.mean)).toBe(true);
    expect(Number.isNaN(histogram.stddev)).toBe(true);
    expect(histogram.percentiles.size).toBe(1);
  });
});
