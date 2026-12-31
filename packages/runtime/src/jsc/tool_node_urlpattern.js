// Lazy-loaded WHATWG URLPattern (globalThis.URLPattern + node:url URLPattern).
globalThis.__home_tool_init_urlpattern = function() {
  'use strict';
  // WHATWG URLPattern (globalThis.URLPattern + node:url URLPattern)
  if (typeof globalThis.URLPattern !== 'function') {
    const URL_PATTERN_PARTS = ['protocol', 'username', 'password', 'hostname', 'port', 'pathname', 'search', 'hash'];
    const PART_DELIMS = {
      protocol: '',
      username: '',
      password: '',
      hostname: '.',
      port: '',
      pathname: '/',
      search: '',
      hash: '',
    };

    function escapeRegexStr(s) {
      return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    }

    function compilePatternPart(pattern, delim, ignoreCase) {
      let src = '^';
      const groups = [];
      let nextUnnamed = 0;
      let hasRegExpGroups = false;
      const segChar = delim ? `[^${escapeRegexStr(delim)}]` : '.';
      let i = 0;
      while (i < pattern.length) {
        const ch = pattern[i];
        if (ch === '\\' && i + 1 < pattern.length) {
          src += escapeRegexStr(pattern[i + 1]);
          i += 2;
          continue;
        }
        if (ch === '*') {
          groups.push(String(nextUnnamed++));
          src += '(.*)';
          i++;
          continue;
        }
        if (ch === ':') {
          let j = i + 1;
          while (j < pattern.length && /[A-Za-z0-9_$]/.test(pattern[j])) j++;
          if (j > i + 1) {
            const name = pattern.slice(i + 1, j);
            i = j;
            let body = `${segChar}+`;
            if (i < pattern.length && pattern[i] === '(') {
              let depth = 1;
              let k = i + 1;
              while (k < pattern.length && depth > 0) {
                if (pattern[k] === '\\') k += 2;
                else {
                  if (pattern[k] === '(') depth++;
                  else if (pattern[k] === ')') depth--;
                  k++;
                }
              }
              body = pattern.slice(i + 1, k - 1);
              hasRegExpGroups = true;
              i = k;
            }
            let mod = '';
            if (i < pattern.length && (pattern[i] === '?' || pattern[i] === '+' || pattern[i] === '*')) {
              mod = pattern[i++];
            }
            groups.push(name);
            if (mod === '?') {
              if (delim && src.endsWith(escapeRegexStr(delim))) {
                src = src.slice(0, -escapeRegexStr(delim).length) + `(?:${escapeRegexStr(delim)}(${body}))?`;
              } else {
                src += `(${body})?`;
              }
            } else if (mod === '*') {
              src += `((?:${body}(?:${escapeRegexStr(delim)}${body})*)?)`;
            } else if (mod === '+') {
              src += `(${body}(?:${escapeRegexStr(delim)}${body})*)`;
            } else {
              src += `(${body})`;
            }
            continue;
          }
        }
        if (ch === '(') {
          let depth = 1;
          let k = i + 1;
          while (k < pattern.length && depth > 0) {
            if (pattern[k] === '\\') k += 2;
            else {
              if (pattern[k] === '(') depth++;
              else if (pattern[k] === ')') depth--;
              k++;
            }
          }
          const body = pattern.slice(i + 1, k - 1);
          i = k;
          let mod = '';
          if (i < pattern.length && (pattern[i] === '?' || pattern[i] === '+' || pattern[i] === '*')) mod = pattern[i++];
          groups.push(String(nextUnnamed++));
          hasRegExpGroups = true;
          src += `(${body})${mod}`;
          continue;
        }
        if (ch === '{') {
          let depth = 1;
          let k = i + 1;
          while (k < pattern.length && depth > 0) {
            if (pattern[k] === '\\') k += 2;
            else {
              if (pattern[k] === '{') depth++;
              else if (pattern[k] === '}') depth--;
              k++;
            }
          }
          const inner = pattern.slice(i + 1, k - 1);
          i = k;
          let mod = '';
          if (i < pattern.length && (pattern[i] === '?' || pattern[i] === '+' || pattern[i] === '*')) mod = pattern[i++];
          const sub = compilePatternPart(inner, delim, ignoreCase);
          for (const g of sub.groups) groups.push(g);
          if (sub.hasRegExpGroups) hasRegExpGroups = true;
          const innerSrc = sub.source.slice(1, -1);
          src += `(?:${innerSrc})${mod}`;
          continue;
        }
        src += escapeRegexStr(ch);
        i++;
      }
      src += '$';
      try {
        return { regex: new RegExp(src, ignoreCase ? 'i' : ''), source: src, groups, hasRegExpGroups };
      } catch (e) {
        throw new TypeError(`Invalid URLPattern regular expression: ${e && e.message ? e.message : String(e)}`);
      }
    }

    function parseUrlPatternString(input, baseURL) {
      let s = String(input);
      if (baseURL !== undefined) {
        const base = new URL(String(baseURL));
        if (!/^[A-Za-z][A-Za-z0-9+.-]*:/.test(s)) {
          if (s.startsWith('//')) s = base.protocol + s;
          else if (s.startsWith('/')) s = `${base.protocol}//${base.host}${s}`;
          else if (s.startsWith('?')) s = `${base.protocol}//${base.host}${base.pathname}${s}`;
          else if (s.startsWith('#')) s = `${base.protocol}//${base.host}${base.pathname}${base.search}${s}`;
          else {
            const baseDir = base.pathname.slice(0, base.pathname.lastIndexOf('/') + 1);
            s = `${base.protocol}//${base.host}${baseDir}${s}`;
          }
        }
      }
      const out = { protocol: '*', username: '*', password: '*', hostname: '*', port: '*', pathname: '*', search: '*', hash: '*' };
      let rest = s;
      const hashIdx = rest.indexOf('#');
      if (hashIdx !== -1) { out.hash = rest.slice(hashIdx + 1); rest = rest.slice(0, hashIdx); }
      const searchIdx = rest.indexOf('?');
      if (searchIdx !== -1) { out.search = rest.slice(searchIdx + 1); rest = rest.slice(0, searchIdx); }
      const protoMatch = /^([A-Za-z*][A-Za-z0-9+.\-*]*):/.exec(rest);
      if (protoMatch) {
        out.protocol = protoMatch[1];
        rest = rest.slice(protoMatch[0].length);
      }
      if (rest.startsWith('//')) {
        rest = rest.slice(2);
        const slashIdx = rest.indexOf('/');
        let authority = slashIdx === -1 ? rest : rest.slice(0, slashIdx);
        out.pathname = slashIdx === -1 ? '/' : rest.slice(slashIdx);
        const atIdx = authority.lastIndexOf('@');
        if (atIdx !== -1) {
          const userInfo = authority.slice(0, atIdx);
          authority = authority.slice(atIdx + 1);
          const colonIdx = userInfo.indexOf(':');
          if (colonIdx !== -1) {
            out.username = userInfo.slice(0, colonIdx);
            out.password = userInfo.slice(colonIdx + 1);
          } else {
            out.username = userInfo;
          }
        }
        const hostColon = authority.startsWith('[')
          ? (authority.indexOf(']:') !== -1 ? authority.indexOf(']:') + 1 : -1)
          : authority.lastIndexOf(':');
        if (hostColon !== -1 && /^\d+$|^\*$/.test(authority.slice(hostColon + 1))) {
          out.hostname = authority.slice(0, hostColon);
          out.port = authority.slice(hostColon + 1);
        } else {
          out.hostname = authority || '*';
          out.port = '';
        }
      } else if (rest.length > 0) {
        out.pathname = rest;
      }
      return out;
    }

    function normalizePatternInit(input, baseURL) {
      if (typeof input === 'string') return parseUrlPatternString(input, baseURL);
      if (input === undefined) return { protocol: '*', username: '*', password: '*', hostname: '*', port: '*', pathname: '*', search: '*', hash: '*' };
      if (typeof input !== 'object' || input === null) throw new TypeError('URLPattern input must be a string or object');
      const init = {};
      const base = input.baseURL !== undefined ? new URL(String(input.baseURL)) : (baseURL !== undefined ? new URL(String(baseURL)) : null);
      const inheritDefaults = base
        ? {
            protocol: base.protocol.replace(/:$/, ''),
            username: '*',
            password: '*',
            hostname: base.hostname,
            port: base.port,
            pathname: base.pathname,
            search: base.search.replace(/^\?/, ''),
            hash: base.hash.replace(/^#/, ''),
          }
        : { protocol: '*', username: '*', password: '*', hostname: '*', port: '*', pathname: '*', search: '*', hash: '*' };
      let inherited = Boolean(base);
      for (const part of URL_PATTERN_PARTS) {
        if (input[part] !== undefined) {
          let v = String(input[part]);
          if (part === 'protocol' && v.endsWith(':')) v = v.slice(0, -1);
          if (part === 'search' && v.startsWith('?')) v = v.slice(1);
          if (part === 'hash' && v.startsWith('#')) v = v.slice(1);
          init[part] = v;
          inherited = false;
        } else {
          init[part] = inherited ? inheritDefaults[part] : '*';
        }
      }
      return init;
    }

    const kUrlPatCompiled = Symbol('kUrlPatCompiled');
    const kUrlPatParts = Symbol('kUrlPatParts');
    const kUrlPatHasRegex = Symbol('kUrlPatHasRegex');

    class URLPattern {
      constructor(input = {}, baseURLOrOpts, maybeOpts) {
        let baseURL;
        let opts;
        if (typeof input === 'object' && input !== null) {
          if (typeof baseURLOrOpts === 'string') throw new TypeError('URLPattern cannot accept both an object input and a baseURL argument');
          opts = baseURLOrOpts && typeof baseURLOrOpts === 'object' ? baseURLOrOpts : {};
        } else {
          if (typeof baseURLOrOpts === 'object' && baseURLOrOpts !== null) {
            opts = baseURLOrOpts;
          } else {
            baseURL = baseURLOrOpts;
            opts = maybeOpts && typeof maybeOpts === 'object' ? maybeOpts : {};
          }
        }
        const parts = normalizePatternInit(input, baseURL);
        const ignoreCase = Boolean(opts.ignoreCase);
        const compiled = {};
        let hasRegExpGroups = false;
        for (const p of URL_PATTERN_PARTS) {
          const c = compilePatternPart(parts[p], PART_DELIMS[p], ignoreCase || p === 'protocol' || p === 'hostname');
          compiled[p] = c;
          if (c.hasRegExpGroups) hasRegExpGroups = true;
        }
        this[kUrlPatParts] = parts;
        this[kUrlPatCompiled] = compiled;
        this[kUrlPatHasRegex] = hasRegExpGroups;
      }
      get protocol() { return this[kUrlPatParts].protocol; }
      get username() { return this[kUrlPatParts].username; }
      get password() { return this[kUrlPatParts].password; }
      get hostname() { return this[kUrlPatParts].hostname; }
      get port() { return this[kUrlPatParts].port; }
      get pathname() { return this[kUrlPatParts].pathname; }
      get search() { return this[kUrlPatParts].search; }
      get hash() { return this[kUrlPatParts].hash; }
      get hasRegExpGroups() { return this[kUrlPatHasRegex]; }

      exec(input, baseURL) {
        const inputs = baseURL !== undefined ? [input, baseURL] : [input];
        let values;
        if (typeof input === 'string' || input instanceof URL) {
          let u;
          try { u = baseURL !== undefined ? new URL(String(input), String(baseURL)) : new URL(String(input)); }
          catch { return null; }
          values = {
            protocol: u.protocol.replace(/:$/, ''),
            username: u.username,
            password: u.password,
            hostname: u.hostname,
            port: u.port,
            pathname: u.pathname,
            search: u.search.replace(/^\?/, ''),
            hash: u.hash.replace(/^#/, ''),
          };
        } else if (input && typeof input === 'object') {
          let base = null;
          if (input.baseURL !== undefined) {
            try { base = new URL(String(input.baseURL)); } catch { return null; }
          }
          values = {
            protocol: input.protocol !== undefined ? String(input.protocol).replace(/:$/, '') : (base ? base.protocol.replace(/:$/, '') : ''),
            username: input.username !== undefined ? String(input.username) : (base ? base.username : ''),
            password: input.password !== undefined ? String(input.password) : (base ? base.password : ''),
            hostname: input.hostname !== undefined ? String(input.hostname) : (base ? base.hostname : ''),
            port: input.port !== undefined ? String(input.port) : (base ? base.port : ''),
            pathname: input.pathname !== undefined ? String(input.pathname) : (base ? base.pathname : ''),
            search: input.search !== undefined ? String(input.search).replace(/^\?/, '') : (base ? base.search.replace(/^\?/, '') : ''),
            hash: input.hash !== undefined ? String(input.hash).replace(/^#/, '') : (base ? base.hash.replace(/^#/, '') : ''),
          };
        } else {
          return null;
        }

        const result = { inputs };
        const compiled = this[kUrlPatCompiled];
        for (const p of URL_PATTERN_PARTS) {
          const val = values[p];
          const comp = compiled[p];
          const m = comp.regex.exec(val);
          if (!m) return null;
          const groups = {};
          for (let i = 0; i < comp.groups.length; i++) {
            groups[comp.groups[i]] = m[i + 1];
          }
          result[p] = { input: val, groups };
        }
        return result;
      }

      test(input, baseURL) {
        return this.exec(input, baseURL) !== null;
      }
    }

    globalThis.URLPattern = URLPattern;
  }

  return globalThis.URLPattern;
};
