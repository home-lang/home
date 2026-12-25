// `home build <entrypoints> [flags]`: maps the `bun build` command line onto
// `Bun.build()`. https://bun.sh/docs/bundler#cli-usage
(async () => {
  'use strict';
  const fs = require('node:fs');
  const path = require('node:path');

  function fail(message) {
    console.error(`error: ${message}`);
    process.exit(1);
  }

  // Bun's layout: the source line, a caret, the message and the place.
  function describe({ level, message, position }) {
    const text = `${level === 'warning' ? 'warn' : level}: ${message}`;
    if (!position || !position.file) return text;
    const { file, line, column, lineText } = position;
    const label = `${line} | `;
    // A minified file can be a single line of any length.
    const excerpt = lineText && column <= 160 ? `${label}${lineText.slice(0, 200)}\n${' '.repeat(label.length + Math.max(0, column - 1))}^\n` : '';
    return `${excerpt}${text}\n    at ${file}${line > 0 ? `:${line}:${column}` : ''}`;
  }

  const args = process.argv.slice(2);
  const entrypoints = [];
  const options = { target: 'browser', minify: {}, external: [], conditions: [], define: {}, loader: {}, drop: [], naming: {}, throw: false };
  const compile = {};
  let compiling = false;
  let bundling = true;
  let production = false;
  let formatSet = false;

  // Flags that take a value, as `--flag value` or `--flag=value`.
  const valued = {
    '--outfile': value => { options.outfile = value; },
    '--outdir': value => { options.outdir = value; },
    '--root': value => { options.root = value; },
    '--target': value => { options.target = value; },
    '--format': value => { options.format = value; formatSet = true; },
    '--packages': value => { options.packages = value; },
    '--external': value => { options.external.push(value); },
    '--entry-naming': value => { options.naming.entry = value; },
    '--chunk-naming': value => { options.naming.chunk = value; },
    '--asset-naming': value => { options.naming.asset = value; },
    '--public-path': value => { options.publicPath = value; },
    '--banner': value => { options.banner = value; },
    '--footer': value => { options.footer = value; },
    '--env': value => { options.env = value === '1' ? 'inline' : value === '0' ? 'disable' : value; },
    '--conditions': value => { options.conditions.push(value); },
    '--drop': value => { options.drop.push(value); },
    '--compile-executable-path': value => { compile.executablePath = value; },
    '--define': value => {
      const at = value.search(/[:=]/);
      if (at <= 0) fail(`--define expects KEY=VALUE, got '${value}'`);
      options.define[value.slice(0, at)] = value.slice(at + 1);
    },
    '--loader': value => {
      const at = value.indexOf(':');
      if (at <= 0) fail(`--loader expects .ext:loader, got '${value}'`);
      options.loader[value.slice(0, at)] = value.slice(at + 1);
    },
  };
  const short = { '-o': '--outfile', '-e': '--external', '-d': '--define', '-l': '--loader' };
  const flags = {
    '--compile': () => { compiling = true; },
    '--bytecode': () => { options.bytecode = true; },
    '--splitting': () => { options.splitting = true; },
    '--production': () => { production = true; },
    '--no-bundle': () => { bundling = false; },
    '--minify': () => { options.minify = { whitespace: true, syntax: true, identifiers: true }; },
    '--minify-whitespace': () => { options.minify.whitespace = true; },
    '--minify-syntax': () => { options.minify.syntax = true; },
    '--minify-identifiers': () => { options.minify.identifiers = true; },
    '--keep-names': () => { options.minify.keepNames = true; },
    '--sourcemap': () => { options.sourcemap = 'linked'; },
    '--metafile': () => { options.metafile = 'meta.json'; },
  };
  // Flags whose value is only accepted in the `--flag=value` form.
  const optional = {
    '--sourcemap': value => { options.sourcemap = value; },
    '--metafile': value => { options.metafile = value; },
  };

  for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (arg === '--') {
      entrypoints.push(...args.slice(i + 1));
      break;
    }
    if (!arg.startsWith('-') || arg === '-') {
      entrypoints.push(arg);
      continue;
    }
    const equals = arg.indexOf('=');
    const raw = equals === -1 ? arg : arg.slice(0, equals);
    const name = short[raw] || raw;
    if (equals !== -1 && Object.hasOwn(optional, name)) optional[name](arg.slice(equals + 1));
    else if (equals === -1 && Object.hasOwn(flags, name)) flags[name]();
    else if (Object.hasOwn(valued, name)) {
      if (equals === -1 && i + 1 >= args.length) fail(`'${raw}' requires a value`);
      valued[name](equals === -1 ? args[++i] : arg.slice(equals + 1));
    } else fail(`unsupported 'home build' flag '${raw}'`);
  }

  if (entrypoints.length === 0) fail('missing entrypoints. What would you like to bundle?\n\nusage: home build <entrypoint> [...<entrypoints>] [flags]');
  if (options.target.startsWith('bun-')) compile.target = options.target;
  if (options.bytecode && !compiling) fail("'--bytecode' requires '--compile'");
  if (production) {
    process.env.NODE_ENV = 'production';
    options.minify = { whitespace: true, syntax: true, identifiers: true, keepNames: options.minify.keepNames };
  } else options.conditions.push('development');

  // Without a link step references stay as written, and so do `@import`s.
  function printStylesheet(entry, source) {
    const label = path.relative(process.cwd(), path.resolve(entry)).replace(/\\/g, '/');
    const file = { path: label, source, modules: label.length > '.module.css'.length && label.endsWith('.module.css') };
    const ask = request => {
      const answer = JSON.parse(globalThis.__home_tool_css(JSON.stringify({ target: options.target, files: [file], ...request })));
      if (answer.errors.length > 0) fail(answer.errors.map(({ text, line, column }) => `${text}${typeof line === 'number' ? `\n    at ${label}:${line + 1}:${column}` : ''}`).join('\nerror: '));
      return answer;
    };
    file.records = ask({ op: 'scan' }).records.map(({ url }) => ({ url }));
    const { whitespace = false, syntax = false, identifiers = false } = options.minify;
    return ask({ op: 'link', bare: true, roots: [0], minify_whitespace: whitespace, minify: whitespace || syntax || identifiers }).code;
  }

  if (!bundling) {
    if (compiling) fail("'--no-bundle' cannot be used with '--compile'");
    if (entrypoints.length > 1 && !options.outdir) fail("'--no-bundle' with multiple entrypoints requires '--outdir'");
    const absolute = entrypoints.map(entry => path.resolve(entry));
    let root = options.root ? path.resolve(options.root) : path.dirname(absolute[0]);
    while (!options.root && !absolute.every(entry => entry.startsWith(root.endsWith(path.sep) ? root : root + path.sep))) root = path.dirname(root);
    for (const [index, entry] of entrypoints.entries()) {
      const ext = path.extname(entry);
      const loader = options.loader[ext] || (ext === '.js' ? 'jsx' : ext.replace(/^\.(?:[mc](?=[jt]s$))?/, ''));
      const isStylesheet = loader === 'css';
      const source = fs.readFileSync(entry, 'utf8');
      let code;
      if (isStylesheet) code = printStylesheet(entry, source.replace(/^\uFEFF/, ''));
      else code = new Bun.Transpiler({ loader, target: options.target, define: options.define }).transformSync(source);
      const text = [options.banner, code.replace(/\n?$/, ''), options.footer].filter(part => part !== undefined).join('\n') + '\n';
      const parsed = path.parse(path.relative(root, absolute[index]));
      const destination = options.outdir ? path.join(options.outdir, parsed.dir, `${parsed.name}.${isStylesheet ? 'css' : 'js'}`) : options.outfile;
      if (!destination) {
        process.stdout.write(text);
        continue;
      }
      fs.mkdirSync(path.dirname(path.resolve(destination)), { recursive: true });
      fs.writeFileSync(destination, text);
    }
    return;
  }

  const outfile = options.outfile;
  delete options.outfile;
  if (compiling) {
    if (entrypoints.length > 1) fail("'--compile' accepts a single entrypoint");
    if (formatSet && options.format !== 'esm' && options.format !== 'cjs') fail("'--compile' supports only the 'esm' and 'cjs' formats");
    options.compile = Object.assign(compile, outfile ? { outfile } : {});
    options.target = 'bun';
  } else if (outfile) {
    if (entrypoints.length > 1) fail('cannot use --outfile with multiple entrypoints; use --outdir');
    if (!options.outdir) options.outdir = path.dirname(outfile);
    options.naming.entry = path.basename(outfile);
  }

  const result = await Bun.build(Object.assign(options, { entrypoints }));
  if (result.logs.length > 0) console.error(result.logs.map(describe).join('\n\n'));
  if (!result.success) process.exit(1);
  if (!options.outdir && !compiling) {
    if (result.outputs.length > 1) fail('cannot write multiple output files without an output directory');
    process.stdout.write(await result.outputs[0].text());
    return;
  }
  for (const output of result.outputs) {
    const label = { 'entry-point': 'entry point', sourcemap: 'source map' }[output.kind] || output.kind;
    console.log(`  ${path.relative(process.cwd(), output.path) || output.path}  ${(output.size / 1000).toFixed(2)} KB  (${label})`);
  }
})().catch(error => {
  console.error(`error: ${error && error.message ? error.message : error}`);
  process.exit(1);
});
