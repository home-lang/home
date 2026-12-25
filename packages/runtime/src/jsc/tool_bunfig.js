// bunfig.toml, as Bun's src/runtime/cli/bunfig.zig reads it. Concatenated in
// front of the program and test drivers; runs in the complete host.
const __homeBunfig = (() => {
  const fs = require('node:fs');
  const path = require('node:path');

  class ConfigError extends Error {}

  const kindOf = value => {
    if (Array.isArray(value)) return 'array';
    if (value === null) return 'null';
    return typeof value;
  };
  const expect = (value, kind) => {
    if (kindOf(value) !== kind) throw new ConfigError(`expected ${kind} but received ${kindOf(value)}`);
    return value;
  };
  const stringList = (value, name) => {
    if (typeof value === 'string') return [value];
    if (!Array.isArray(value)) throw new ConfigError(`${name} must be a string or array of strings`);
    if (value.some(item => typeof item !== 'string')) throw new ConfigError(`${name} array must contain only strings`);
    return value;
  };
  const preloadList = value => {
    if (typeof value === 'string') return value === '' ? [] : [value];
    if (!Array.isArray(value)) throw new ConfigError('Expected preload to be an array');
    return value.map(item => expect(item, 'string')).filter(item => item !== '');
  };

  const testOptions = (test, options) => {
    if (test.root !== undefined) options.root = typeof test.root === 'string' ? test.root : '';
    if (test.preload !== undefined) options.preloads = preloadList(test.preload);
    for (const name of ['smol', 'coverage', 'onlyFailures', 'coverageIgnoreSourcemaps', 'coverageSkipTestFiles', 'randomize']) {
      if (test[name] !== undefined) options[name] = expect(test[name], 'boolean');
    }
    if (test.reporter !== undefined) {
      expect(test.reporter, 'object');
      if (test.reporter.junit !== undefined) {
        options.reporter = 'junit';
        options.reporterOutfile = expect(test.reporter.junit, 'string');
      }
      const dots = test.reporter.dots === undefined ? test.reporter.dot : test.reporter.dots;
      if (dots !== undefined && expect(dots, 'boolean') && options.reporter === undefined) options.reporter = 'dots';
    }
    for (const name of ['seed', 'rerunEach', 'retry']) {
      if (test[name] !== undefined) options[name] = expect(test[name], 'number') >>> 0;
    }
    if (options.seed !== undefined && !options.randomize) throw new ConfigError('"seed" can only be used when "randomize" is true');
    if (options.rerunEach && options.retry) throw new ConfigError('"retry" cannot be used with "rerunEach"');
    if (test.pathIgnorePatterns !== undefined) options.pathIgnorePatterns = stringList(test.pathIgnorePatterns, 'pathIgnorePatterns');
  };

  /**
   * The settings that apply to a command. An explicit path must exist; the
   * default `bunfig.toml` may be absent.
   */
  const load = ({ configPath, noConfig, forTests }) => {
    const options = { preloads: [] };
    if (noConfig) return options;
    const file = path.resolve(configPath || 'bunfig.toml');
    let text;
    try {
      text = fs.readFileSync(file, 'utf8');
    } catch (error) {
      if (!configPath) return options;
      console.error(`${error.code || error.message}\nwhile reading config "${file}"`);
      process.exit(1);
    }
    try {
      const config = Bun.TOML.parse(text.replace(/^\uFEFF/, ''));
      // `bun test` runs only the preloads of its own section.
      if (!forTests && config.preload !== undefined) options.preloads = preloadList(config.preload);
      if (forTests && config.test !== undefined) testOptions(expect(config.test, 'object'), options);
    } catch (error) {
      console.error(`error: ${error && error.message ? error.message : error}\n    at ${file}\nerror: Invalid Bunfig: failed to load bunfig`);
      process.exit(1);
    }
    return options;
  };

  /** Absolute paths of the modules to run before a program or test file. */
  const resolvePreloads = specifiers => specifiers.map(specifier => {
    const from = path.join(process.cwd(), '[preload].js');
    for (const candidate of path.isAbsolute(specifier) || specifier.startsWith('.') ? [specifier] : [`./${specifier}`, specifier]) {
      try {
        return Home.resolveModule(candidate, from);
      } catch {}
    }
    console.error(`error: preload not found ${JSON.stringify(specifier)}`);
    process.exit(1);
  });

  return { load, resolvePreloads };
})();
