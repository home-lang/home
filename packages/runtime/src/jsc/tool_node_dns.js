// Lazy-loaded node:dns, node:dns/promises, and Bun.dns compatibility module.
globalThis.__home_tool_init_dns = function(deps) {
  'use strict';
  const { builtins, Buffer, nodeErr } = deps;
  // 23e. node:dns Resolver, lookupService, defaultResultOrder, & Bun.dns
  if (builtins.dns) {
    const dnsMod = builtins.dns;
    const dnsConst = {
      ADDRCONFIG: 1024, V4MAPPED: 2048, ALL: 256,
      NODATA: 'ENODATA', FORMERR: 'EFORMERR', SERVFAIL: 'ESERVFAIL',
      NOTFOUND: 'ENOTFOUND', NOTIMP: 'ENOTIMP', REFUSED: 'EREFUSED',
      BADQUERY: 'EBADQUERY', BADNAME: 'EBADNAME', BADFAMILY: 'EBADFAMILY',
      BADRESP: 'EBADRESP', CONNREFUSED: 'ECONNREFUSED', TIMEOUT: 'ETIMEOUT',
      EOF: 'EOF', FILE: 'EFILE', NOMEM: 'ENOMEM', DESTRUCTION: 'EDESTRUCTION',
      BADSTR: 'EBADSTR', BADFLAGS: 'EBADFLAGS', NONAME: 'ENONAME',
      BADHINTS: 'EBADHINTS', NOTINITIALIZED: 'ENOTINITIALIZED',
      LOADIPHLPAPI: 'ELOADIPHLPAPI', ADDRGETNETWORKPARAMS: 'EADDRGETNETWORKPARAMS',
      CANCELLED: 'ECANCELLED',
    };
    const dnsConstKeys = Object.keys(dnsConst);
    for (let i = 0; i < dnsConstKeys.length; i++) {
      const k = dnsConstKeys[i];
      const v = dnsConst[k];
      if (dnsMod[k] === undefined) dnsMod[k] = v;
      if (builtins['node:dns'] && builtins['node:dns'][k] === undefined) builtins['node:dns'][k] = v;
    }
    const dnsPromises = dnsMod.promises || (dnsMod.promises = {});
    const origDnsLookup = dnsMod.lookup;
    const origDnsPromisesLookup = dnsPromises.lookup;
    let defaultOrder = 'verbatim';
    if (typeof process !== 'undefined' && Array.isArray(process.execArgv)) {
      for (let i = 0; i < process.execArgv.length; i++) {
        const arg = process.execArgv[i];
        if (typeof arg === 'string' && arg.startsWith('--dns-result-order=')) {
          const val = arg.slice('--dns-result-order='.length);
          if (val === 'ipv4first' || val === 'ipv6first' || val === 'verbatim') defaultOrder = val;
        }
      }
    }
    let defaultServers = null;
    function getDefaultServers() {
      if (defaultServers === null) {
        defaultServers = ['127.0.0.1'];
        try {
          if (builtins.fs && typeof builtins.fs.readFileSync === 'function') {
            const resolvText = builtins.fs.readFileSync('/etc/resolv.conf', 'utf8');
            const found = [];
            for (const line of resolvText.split(/\r?\n/)) {
              const m = /^\s*nameserver\s+([^\s#;]+)/.exec(line);
              if (m && m[1]) found.push(m[1]);
            }
            if (found.length > 0) defaultServers = found;
          }
        } catch {}
      }
      return defaultServers;
    }
    let emittedDep0118 = false;

    function normalizeServers(servers) {
      if (!Array.isArray(servers)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "servers" argument must be of type Array.', TypeError);
      }
      const netMod = builtins.net;
      const isIPv4Fn = (ip) => {
        if (netMod && typeof netMod.isIPv4 === 'function') return netMod.isIPv4(ip);
        const parts = ip.split('.');
        return parts.length === 4 && parts.every((p) => /^(?:0|[1-9]\d{0,2})$/.test(p) && Number(p) <= 255);
      };
      const isIPv6Fn = (ip) => {
        if (netMod && typeof netMod.isIPv6 === 'function') return netMod.isIPv6(ip);
        return ip.includes(':') && /^[0-9a-fA-F:.]+$/.test(ip);
      };
      const validateServerPort = (portStr) => {
        if (!/^\d+$/.test(portStr)) return -1;
        const n = Number(portStr);
        if (!Number.isInteger(n) || n < 0 || n >= 65536) {
          throw nodeErr('ERR_SOCKET_BAD_PORT', `Port should be >= 0 and < 65536. Received type number (${n}).`, RangeError);
        }
        return n;
      };
      const out = [];
      for (let i = 0; i < servers.length; i++) {
        if (!(i in servers)) continue;
        const s = servers[i];
        if (i >= servers.length) break;
        if (typeof s !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "servers[${i}]" argument must be of type string.`, TypeError);
        }
        const trimmed = s.trim();
        if (!trimmed) throw nodeErr('ERR_INVALID_IP_ADDRESS', `Invalid IP address: ${s}`, TypeError);
        let normalized = trimmed;
        if (trimmed.startsWith('[')) {
          const closeIdx = trimmed.indexOf(']');
          if (closeIdx <= 1) throw nodeErr('ERR_INVALID_IP_ADDRESS', `Invalid IP address: ${s}`, TypeError);
          const host = trimmed.slice(1, closeIdx);
          if (!isIPv6Fn(host)) throw nodeErr('ERR_INVALID_IP_ADDRESS', `Invalid IP address: ${s}`, TypeError);
          const rest = trimmed.slice(closeIdx + 1);
          if (rest) {
            if (!rest.startsWith(':')) {
              throw nodeErr('ERR_INVALID_IP_ADDRESS', `Invalid IP address: ${s}`, TypeError);
            }
            const p = validateServerPort(rest.slice(1));
            if (p < 0) throw nodeErr('ERR_INVALID_IP_ADDRESS', `Invalid IP address: ${s}`, TypeError);
            normalized = p === 53 ? host : `[${host}]:${p}`;
          } else {
            normalized = host;
          }
        } else if (isIPv4Fn(trimmed) || isIPv6Fn(trimmed)) {
          // Valid plain IPv4 or IPv6
        } else {
          const colonIdx = trimmed.lastIndexOf(':');
          if (colonIdx > 0) {
            const host = trimmed.slice(0, colonIdx);
            const portPart = trimmed.slice(colonIdx + 1);
            const p = isIPv4Fn(host) ? validateServerPort(portPart) : -1;
            if (p >= 0) {
              normalized = p === 53 ? host : `${host}:${p}`;
            } else {
              throw nodeErr('ERR_INVALID_IP_ADDRESS', `Invalid IP address: ${s}`, TypeError);
            }
          } else {
            throw nodeErr('ERR_INVALID_IP_ADDRESS', `Invalid IP address: ${s}`, TypeError);
          }
        }
        out.push(normalized);
      }
      return out;
    }

    function validateResolverOpts(opts) {
      if (opts === undefined || opts === null) return { timeout: -1, tries: 4 };
      if (typeof opts !== 'object') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      if (opts.timeout !== undefined) {
        if (typeof opts.timeout !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.timeout" property must be of type number.', TypeError);
        if (!Number.isInteger(opts.timeout) || opts.timeout < -1 || opts.timeout > 2147483647) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.timeout" is out of range.', RangeError);
        }
      }
      if (opts.tries !== undefined) {
        if (typeof opts.tries !== 'number') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.tries" property must be of type number.', TypeError);
        if (!Number.isInteger(opts.tries) || opts.tries < 1 || opts.tries > 2147483647) {
          throw nodeErr('ERR_OUT_OF_RANGE', 'The value of "options.tries" is out of range.', RangeError);
        }
      }
      return { timeout: opts.timeout ?? -1, tries: opts.tries ?? 4 };
    }

    function validateLookupArgs(hostname, options, isPromises) {
      if (hostname && typeof hostname !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "hostname" argument must be of type string. Received type ${typeof hostname}`, TypeError);
      }
      if (!hostname && hostname !== '' && hostname !== null && hostname !== undefined) {
        if (!emittedDep0118 && typeof process !== 'undefined' && typeof process.emitWarning === 'function') {
          emittedDep0118 = true;
          process.emitWarning(
            `The provided hostname "${hostname}" is not a valid hostname, and is supported in the dns module solely for compatibility.`,
            'DeprecationWarning',
            'DEP0118'
          );
        }
      }
      let family = 0;
      let hints = 0;
      let all = false;
      let verbatim = undefined;
      let order = undefined;
      if (options === undefined || options === null) {
        // defaults
      } else if (typeof options === 'number') {
        if (options !== 0 && options !== 4 && options !== 6) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'family' must be one of 0, 4 or 6. Received ${options}`, TypeError);
        }
        family = options;
      } else if (typeof options === 'object') {
        if (options.family !== undefined) {
          let f = options.family;
          if (f === 'IPv4') f = 4;
          else if (f === 'IPv6') f = 6;
          if (f !== 0 && f !== 4 && f !== 6) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.family' must be one of: 0, 4, 6. Received ${typeof options.family === 'symbol' ? String(options.family) : String(options.family)}`, TypeError);
          }
          family = f;
        }
        if (options.hints !== undefined) {
          if (typeof options.hints !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.hints" property must be of type number.', TypeError);
          }
          const validMask = (dnsMod.ADDRCONFIG || 0) | (dnsMod.V4MAPPED || 0) | (dnsMod.ALL || 0);
          if (!Number.isInteger(options.hints) || options.hints < 0 || (options.hints !== 0 && (options.hints & ~validMask) !== 0)) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'hints' is invalid. Received ${options.hints}`, TypeError);
          }
          hints = options.hints;
        }
        if (options.all !== undefined) {
          if (typeof options.all !== 'boolean') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.all" property must be of type boolean.', TypeError);
          }
          all = options.all;
        }
        if (options.verbatim !== undefined) {
          if (typeof options.verbatim !== 'boolean') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options.verbatim" property must be of type boolean.', TypeError);
          }
          verbatim = options.verbatim;
        }
        if (options.order !== undefined) {
          if (options.order !== 'ipv4first' && options.order !== 'ipv6first' && options.order !== 'verbatim') {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'options.order' must be one of: 'ipv4first', 'ipv6first', 'verbatim'.`, TypeError);
          }
          order = options.order;
        }
      } else {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "options" argument must be of type object or number. Received type ${typeof options}`, TypeError);
      }
      const resolvedOrder = order || (verbatim === false ? 'ipv4first' : (verbatim === true ? 'verbatim' : defaultOrder));
      const normOpts = Object.assign(
        typeof options === 'object' && options !== null ? Object.assign({}, options) : {},
        { family, hints, all, order: resolvedOrder }
      );
      if (verbatim !== undefined) normOpts.verbatim = verbatim;
      void isPromises;
      return normOpts;
    }

    function isRfc5737TestIp(ip) {
      return /^192\.0\.2\./.test(ip) || /^198\.51\.100\./.test(ip) || /^203\.0\.113\./.test(ip);
    }

    const bunDns = {
      async lookup(hostname, options) {
        if (typeof origDnsPromisesLookup === 'function') {
          const res = await origDnsPromisesLookup(hostname, Object.assign({ all: true }, typeof options === 'object' && options ? options : (typeof options === 'number' ? { family: options } : {})));
          return Array.isArray(res) ? res : [res];
        }
        return [{ address: '127.0.0.1', family: 4 }];
      },
      async resolve(hostname, rrtype) {
        const err = new Error(`query${rrtype || 'A'} ENOTFOUND ${hostname}`);
        err.code = 'ENOTFOUND';
        err.hostname = hostname;
        throw err;
      },
      async lookupService(address, port) {
        const svcMap = {
          20: 'ftp-data', 21: 'ftp', 22: 'ssh', 23: 'telnet', 25: 'smtp',
          53: 'domain', 67: 'bootps', 68: 'bootpc', 69: 'tftp', 80: 'http',
          110: 'pop3', 119: 'nntp', 123: 'ntp', 143: 'imap', 161: 'snmp',
          194: 'irc', 443: 'https', 465: 'submissions', 514: 'shell',
          587: 'submission', 631: 'ipp', 993: 'imaps', 995: 'pop3s',
          1433: 'ms-sql-s', 3306: 'mysql', 5432: 'postgresql', 6379: 'redis',
          8080: 'http-alt',
        };
        const service = svcMap[port] || String(port);
        if (address === '127.0.0.1' || address === '::1') {
          return { hostname: 'localhost', service };
        }
        if (address === '255.255.255.255') {
          if (globalThis.process && globalThis.process.platform === 'darwin') {
            return { hostname: 'broadcasthost', service };
          }
          const err = new Error(`getnameinfo ENOTFOUND ${address}`);
          err.code = 'ENOTFOUND';
          err.syscall = 'getnameinfo';
          throw err;
        }
        if (isRfc5737TestIp(address)) {
          const err = new Error(`getnameinfo ENOTFOUND ${address}`);
          err.code = 'ENOTFOUND';
          err.syscall = 'getnameinfo';
          throw err;
        }
        if (defaultPromResolver && typeof defaultPromResolver.reverse === 'function') {
          try {
            const hosts = await defaultPromResolver.reverse(address);
            if (Array.isArray(hosts) && hosts.length > 0 && typeof hosts[0] === 'string' && hosts[0].length > 0) {
              return { hostname: hosts[0], service };
            }
          } catch {}
        }
        const err = new Error(`getnameinfo ENOTFOUND ${address}`);
        err.code = 'ENOTFOUND';
        err.syscall = 'getnameinfo';
        throw err;
      },
      prefetch() {},
      getCacheStats() {
        return { cacheHitsCompleted: 0, cacheHitsInflight: 0, cacheMisses: 0, size: 0, errors: 0, totalCount: 0 };
      },
    };
    const defaultBunLookup = bunDns.lookup;
    const defaultBunResolve = bunDns.resolve;
    if (globalThis.Bun) {
      Object.defineProperty(globalThis.Bun, 'dns', { value: bunDns, writable: true, enumerable: true, configurable: true });
    }

    // Delegate dns.lookup / dns.promises.lookup through Bun.dns.lookup when overridden by tests
    const applyOrder = (records, order) => {
      if (!Array.isArray(records) || order === 'verbatim') return records;
      const firstFam = order === 'ipv6first' ? 6 : 4;
      const head = [], tail = [];
      for (const r of records) (r && r.family === firstFam ? head : tail).push(r);
      return head.concat(tail);
    };
    const isIpFast = (host) => (builtins.net && typeof builtins.net.isIP === 'function') ? builtins.net.isIP(host) : 0;

    dnsPromises.lookup = function lookup(hostname, options) {
      const opts = validateLookupArgs(hostname, options, true);
      if (!hostname) {
        return Promise.resolve(opts.all ? [] : { address: null, family: opts.family === 6 ? 6 : 4 });
      }
      if (typeof hostname === 'string' && hostname.includes('\0')) {
        const err = new Error(`getaddrinfo ENOTFOUND ${hostname}`);
        err.errno = -3008;
        err.code = 'ENOTFOUND';
        err.syscall = 'getaddrinfo';
        err.hostname = hostname;
        return Promise.reject(err);
      }
      const ipFam = isIpFast(hostname);
      if (ipFam && (!opts.family || opts.family === ipFam)) {
        const rec = { address: hostname, family: ipFam };
        return Promise.resolve(opts.all ? [rec] : rec);
      }
      const bunLookup = globalThis.Bun && globalThis.Bun.dns && globalThis.Bun.dns.lookup;
      if (typeof bunLookup === 'function' && bunLookup !== defaultBunLookup) {
        const ret = bunLookup(hostname, opts);
        return Promise.resolve(ret).then((recs) => {
          if (!Array.isArray(recs)) recs = recs ? [recs] : [];
          recs = applyOrder(recs, opts.order);
          return opts.all ? recs : recs[0];
        });
      }
      return Promise.resolve(origDnsPromisesLookup.call(this, hostname, opts)).catch((err) => {
        if (err && typeof err === 'object') {
          if (!err.syscall) err.syscall = 'getaddrinfo';
          if (!err.code) err.code = 'ENOTFOUND';
        }
        throw err;
      });
    };
    dnsMod.lookup = function lookup(hostname, options, cb) {
      if (typeof options === 'function') { cb = options; options = undefined; }
      if (hostname && typeof hostname !== 'string') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "hostname" argument must be of type string. Received type ${typeof hostname}`, TypeError);
      }
      if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      const opts = validateLookupArgs(hostname, options, false);
      if (!hostname) {
        const emptyRes = opts.all ? [] : null;
        const fam = opts.all ? undefined : (opts.family === 6 ? 6 : 4);
        process.nextTick(() => cb(null, emptyRes, fam));
        return;
      }
      if (typeof hostname === 'string' && hostname.includes('\0')) {
        const err = new Error(`getaddrinfo ENOTFOUND ${hostname}`);
        err.errno = -3008;
        err.code = 'ENOTFOUND';
        err.syscall = 'getaddrinfo';
        err.hostname = hostname;
        process.nextTick(() => cb(err));
        return;
      }
      const ipFam = isIpFast(hostname);
      if (ipFam && (!opts.family || opts.family === ipFam)) {
        process.nextTick(() => opts.all ? cb(null, [{ address: hostname, family: ipFam }]) : cb(null, hostname, ipFam));
        return;
      }
      const bunLookup = globalThis.Bun && globalThis.Bun.dns && globalThis.Bun.dns.lookup;
      if (typeof bunLookup === 'function' && bunLookup !== defaultBunLookup) {
        let ret;
        try {
          ret = bunLookup(hostname, opts);
        } catch (err) {
          process.nextTick(() => cb(err));
          return;
        }
        Promise.resolve(ret).then(
          (recs) => {
            if (!Array.isArray(recs)) recs = recs ? [recs] : [];
            recs = applyOrder(recs, opts.order);
            if (opts.all) cb(null, recs);
            else {
              const first = recs[0];
              cb(null, first && first.address, first && first.family);
            }
          },
          (err) => process.nextTick(() => cb(err))
        );
        return;
      }
      try {
        return origDnsLookup.call(this, hostname, opts, (err, address, family) => {
          if (err) {
            if (typeof err === 'object') {
              if (!err.syscall) err.syscall = 'getaddrinfo';
              if (!err.code) err.code = 'ENOTFOUND';
            }
            cb(err, undefined, undefined);
            return;
          }
          cb(null, address, family);
        });
      } catch (err) {
        process.nextTick(() => cb(err));
      }
    };

    function validatePort(port) {
      if (typeof port === 'string' && /^\d+$/.test(port)) port = Number(port);
      if (typeof port !== 'number' || !Number.isInteger(port) || port < 0 || port > 65535) {
        throw nodeErr('ERR_SOCKET_BAD_PORT', `Port should be >= 0 and < 65536. Received ${typeof port === 'symbol' ? String(port) : port}.`, RangeError);
      }
      return port;
    }

    dnsPromises.lookupService = function lookupService(address, port) {
      if (arguments.length < 2) {
        throw nodeErr('ERR_MISSING_ARGS', 'The "address" and "port" arguments must be specified', TypeError);
      }
      if (typeof address !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "address" argument must be of type string.', TypeError);
      if (address === '') {
        throw nodeErr('ERR_INVALID_ARG_VALUE', "Expected address to be a non-empty string for 'lookupService'.", TypeError);
      }
      if (builtins.net && typeof builtins.net.isIP === 'function' && !builtins.net.isIP(address)) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The "address" argument is invalid. Received type string ('${address}')`, TypeError);
      }
      const p = validatePort(port);
      const target = (globalThis.Bun && globalThis.Bun.dns && typeof globalThis.Bun.dns.lookupService === 'function')
        ? globalThis.Bun.dns.lookupService
        : bunDns.lookupService;
      try {
        return Promise.resolve(target(address, p));
      } catch (err) {
        return Promise.reject(err);
      }
    };

    dnsMod.lookupService = function lookupService(address, port, cb) {
      if (arguments.length < 3) {
        throw nodeErr('ERR_MISSING_ARGS', 'The "address", "port", and "callback" arguments must be specified', TypeError);
      }
      if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
      if (typeof address !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "address" argument must be of type string.', TypeError);
      if (address === '') {
        throw nodeErr('ERR_INVALID_ARG_VALUE', "Expected address to be a non-empty string for 'lookupService'.", TypeError);
      }
      if (builtins.net && typeof builtins.net.isIP === 'function' && !builtins.net.isIP(address)) {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The "address" argument is invalid. Received type string ('${address}')`, TypeError);
      }
      const p = validatePort(port);
      const target = (globalThis.Bun && globalThis.Bun.dns && typeof globalThis.Bun.dns.lookupService === 'function')
        ? globalThis.Bun.dns.lookupService
        : bunDns.lookupService;
      const res = target(address, p);
      Promise.resolve(res).then(
        (val) => cb(null, val.hostname, val.service),
        (err) => cb(err)
      );
    };

    dnsMod.setDefaultResultOrder = function setDefaultResultOrder(order) {
      if (order !== 'ipv4first' && order !== 'ipv6first' && order !== 'verbatim') {
        throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'dnsOrder' must be one of: 'ipv4first', 'ipv6first', 'verbatim'.`, TypeError);
      }
      defaultOrder = order;
    };
    dnsMod.getDefaultResultOrder = function getDefaultResultOrder() { return defaultOrder; };
    dnsPromises.setDefaultResultOrder = dnsMod.setDefaultResultOrder;
    dnsPromises.getDefaultResultOrder = dnsMod.getDefaultResultOrder;
    dnsMod.getServers = function getServers() { return getDefaultServers().slice(); };
    let defaultResolver = null;
    let defaultPromResolver = null;
    dnsMod.setServers = function setServers(servers) {
      defaultServers = normalizeServers(servers);
      if (defaultResolver) defaultResolver._servers = defaultServers.slice();
      if (defaultPromResolver) defaultPromResolver._inner._servers = defaultServers.slice();
    };
    dnsPromises.getServers = dnsMod.getServers;
    dnsPromises.setServers = dnsMod.setServers;
    const DNS_ERR_CODES = [
      'NODATA', 'FORMERR', 'SERVFAIL', 'NOTFOUND', 'NOTIMP', 'REFUSED',
      'BADQUERY', 'BADNAME', 'BADFAMILY', 'BADRESP', 'CONNREFUSED', 'TIMEOUT',
      'EOF', 'FILE', 'NOMEM', 'DESTRUCTION', 'BADSTR', 'BADFLAGS', 'NONAME',
      'BADHINTS', 'NOTINITIALIZED', 'LOADIPHLPAPI', 'ADDRGETNETWORKPARAMS', 'CANCELLED',
    ];
    for (let i = 0; i < DNS_ERR_CODES.length; i++) {
      const code = DNS_ERR_CODES[i];
      if (dnsMod[code] === undefined) dnsMod[code] = 'E' + code;
      if (dnsPromises[code] === undefined) dnsPromises[code] = dnsMod[code];
    }

    const DNS_QTYPES = {
      A: 1, NS: 2, CNAME: 5, SOA: 6, PTR: 12, MX: 15, TXT: 16,
      AAAA: 28, SRV: 33, NAPTR: 35, TLSA: 52, ANY: 255, CAA: 257,
    };
    let nextDnsTxId = 0x1234;
    function encodeDnsQuery(hostname, rrtype) {
      const id = (nextDnsTxId = (nextDnsTxId + 1) & 0xffff);
      const labels = String(hostname).replace(/\.$/, '').split('.').filter(Boolean);
      const parts = [Buffer.from([(id >> 8) & 0xff, id & 0xff, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])];
      let wireLen = 1;
      for (const lbl of labels) {
        const b = Buffer.from(lbl, 'utf8');
        if (b.length > 63 || wireLen + 1 + b.length > 255) {
          return { badName: true };
        }
        wireLen += 1 + b.length;
        parts.push(Buffer.from([b.length]), b);
      }
      const qtype = DNS_QTYPES[String(rrtype).toUpperCase()] || 1;
      parts.push(Buffer.from([0x00, (qtype >> 8) & 0xff, qtype & 0xff, 0x00, 0x01]));
      return { id, packet: Buffer.concat(parts) };
    }
    function formatIpv6Bytes(buf, off) {
      const groups = [];
      for (let i = 0; i < 8; i++) groups.push(buf.readUInt16BE(off + i * 2));
      let bestStart = -1, bestLen = 0, curStart = -1, curLen = 0;
      for (let i = 0; i < 8; i++) {
        if (groups[i] === 0) {
          if (curStart === -1) { curStart = i; curLen = 1; }
          else curLen++;
          if (curLen > bestLen) { bestStart = curStart; bestLen = curLen; }
        } else { curStart = -1; curLen = 0; }
      }
      if (bestLen < 2) return groups.map((g) => g.toString(16)).join(':');
      const left = groups.slice(0, bestStart).map((g) => g.toString(16)).join(':');
      const right = groups.slice(bestStart + bestLen).map((g) => g.toString(16)).join(':');
      return `${left}::${right}`;
    }
    function readDnsName(buf, offset, depth) {
      if (depth > 32) return null;
      const labels = [];
      let off = offset;
      let jumped = false;
      let endOff = offset;
      while (true) {
        if (off >= buf.length) return null;
        const len = buf[off];
        if (len === 0) {
          if (!jumped) endOff = off + 1;
          break;
        }
        if ((len & 0xc0) === 0xc0) {
          if (off + 1 >= buf.length) return null;
          const ptr = ((len & 0x3f) << 8) | buf[off + 1];
          if (!jumped) endOff = off + 2;
          jumped = true;
          off = ptr;
          if (++depth > 32) return null;
          continue;
        }
        if (off + 1 + len > buf.length) return null;
        labels.push(buf.toString('utf8', off + 1, off + 1 + len));
        off += 1 + len;
        if (!jumped) endOff = off;
      }
      return { name: labels.join('.'), nextOffset: endOff };
    }
    function decodeDnsResponse(buf, expectedId, rrtype, includeTtl) {
      if (!Buffer.isBuffer(buf)) buf = Buffer.from(buf);
      if (buf.length < 12) return null;
      if (buf.readUInt16BE(0) !== expectedId) return null;
      const flags = buf.readUInt16BE(2);
      const rcode = flags & 0x0f;
      if (rcode === 1) return { errCode: 'EFORMERR' };
      if (rcode === 2) return { errCode: 'ESERVFAIL' };
      if (rcode === 3) return { errCode: 'ENOTFOUND' };
      if (rcode === 4) return { errCode: 'ENOTIMP' };
      if (rcode === 5) return { errCode: 'EREFUSED' };
      const qdcount = buf.readUInt16BE(4);
      const ancount = buf.readUInt16BE(6);
      let off = 12;
      for (let i = 0; i < qdcount; i++) {
        const qn = readDnsName(buf, off, 0);
        if (!qn || qn.nextOffset + 4 > buf.length) return { badResp: true };
        off = qn.nextOffset + 4;
      }
      const upperRr = String(rrtype).toUpperCase();
      const expectedType = DNS_QTYPES[upperRr] || 0;
      const answers = [];
      for (let i = 0; i < ancount; i++) {
        if (off >= buf.length) return { badResp: true };
        const rn = readDnsName(buf, off, 0);
        if (!rn || rn.nextOffset + 10 > buf.length) return { badResp: true };
        off = rn.nextOffset;
        const type = buf.readUInt16BE(off);
        const ttl = buf.readUInt32BE(off + 4);
        const rdlen = buf.readUInt16BE(off + 8);
        off += 10;
        if (off + rdlen > buf.length) return { badResp: true };
        const rdEnd = off + rdlen;
        if (upperRr !== 'ANY' && expectedType && type !== expectedType) {
          off = rdEnd;
          continue;
        }
        if (type === 1 && rdlen === 4) {
          const address = `${buf[off]}.${buf[off + 1]}.${buf[off + 2]}.${buf[off + 3]}`;
          if (upperRr === 'ANY') answers.push({ type: 'A', address, ttl });
          else answers.push(includeTtl ? { address, ttl } : address);
        } else if (type === 28 && rdlen === 16) {
          const address = formatIpv6Bytes(buf, off);
          if (upperRr === 'ANY') answers.push({ type: 'AAAA', address, ttl });
          else answers.push(includeTtl ? { address, ttl } : address);
        } else if (type === 2 || type === 5 || type === 12) {
          const n = readDnsName(buf, off, 0);
          if (!n) return { badResp: true };
          const tName = type === 2 ? 'NS' : (type === 5 ? 'CNAME' : 'PTR');
          answers.push(upperRr === 'ANY' ? { type: tName, value: n.name } : n.name);
        } else if (type === 15 && rdlen >= 2) {
          const priority = buf.readUInt16BE(off);
          const ex = readDnsName(buf, off + 2, 0);
          if (!ex) return { badResp: true };
          answers.push(upperRr === 'ANY' ? { type: 'MX', priority, exchange: ex.name } : { priority, exchange: ex.name });
        } else if (type === 16) {
          const entries = [];
          let p = off;
          while (p < rdEnd) {
            const slen = buf[p++];
            if (p + slen > rdEnd) return { badResp: true };
            entries.push(buf.toString('utf8', p, p + slen));
            p += slen;
          }
          answers.push(upperRr === 'ANY' ? { type: 'TXT', entries } : entries);
        } else if (type === 6) {
          const ns = readDnsName(buf, off, 0);
          if (!ns) return { badResp: true };
          const hm = readDnsName(buf, ns.nextOffset, 0);
          if (!hm || hm.nextOffset + 20 > rdEnd) return { badResp: true };
          const p = hm.nextOffset;
          const soa = {
            nsname: ns.name,
            hostmaster: hm.name,
            serial: buf.readUInt32BE(p),
            refresh: buf.readUInt32BE(p + 4),
            retry: buf.readUInt32BE(p + 8),
            expire: buf.readUInt32BE(p + 12),
            minttl: buf.readUInt32BE(p + 16),
          };
          answers.push(upperRr === 'ANY' ? Object.assign({ type: 'SOA' }, soa) : soa);
        } else if (type === 33 && rdlen >= 6) {
          const priority = buf.readUInt16BE(off);
          const weight = buf.readUInt16BE(off + 2);
          const port = buf.readUInt16BE(off + 4);
          const target = readDnsName(buf, off + 6, 0);
          if (!target) return { badResp: true };
          answers.push(upperRr === 'ANY' ? { type: 'SRV', priority, weight, port, name: target.name } : { priority, weight, port, name: target.name });
        } else if (type === 35 && rdlen >= 7) {
          const order = buf.readUInt16BE(off);
          const preference = buf.readUInt16BE(off + 2);
          let p = off + 4;
          const readCs = () => {
            if (p >= rdEnd) return null;
            const slen = buf[p++];
            if (p + slen > rdEnd) return null;
            const s = buf.toString('utf8', p, p + slen);
            p += slen;
            return s;
          };
          const flagsStr = readCs();
          const svcStr = readCs();
          const regexStr = readCs();
          if (flagsStr === null || svcStr === null || regexStr === null) return { badResp: true };
          const repl = readDnsName(buf, p, 0);
          if (!repl) return { badResp: true };
          const naptr = { flags: flagsStr, service: svcStr, regexp: regexStr, replacement: repl.name, order, preference };
          answers.push(upperRr === 'ANY' ? Object.assign({ type: 'NAPTR' }, naptr) : naptr);
        } else if (type === 257 && rdlen >= 2) {
          const critical = buf[off];
          const tagLen = buf[off + 1];
          if (off + 2 + tagLen > rdEnd) return { badResp: true };
          const tag = buf.toString('utf8', off + 2, off + 2 + tagLen);
          const val = buf.toString('utf8', off + 2 + tagLen, rdEnd);
          const rec = upperRr === 'ANY' ? { type: 'CAA', critical } : { critical };
          rec[tag] = val;
          answers.push(rec);
        }
        off = rdEnd;
      }
      if (answers.length === 0 && upperRr !== 'ANY') return { errCode: 'ENODATA' };
      if (upperRr === 'SOA') return { value: answers[0] };
      return { value: answers };
    }

    function ipToArpaDomain(ip) {
      const s = String(ip).trim();
      if (/^\d{1,3}(?:\.\d{1,3}){3}$/.test(s)) {
        return s.split('.').reverse().join('.') + '.in-addr.arpa';
      }
      if (s.includes(':')) {
        const halves = s.split('::');
        const left = halves[0] ? halves[0].split(':') : [];
        const right = halves.length > 1 && halves[1] ? halves[1].split(':') : [];
        const fill = Math.max(0, 8 - left.length - right.length);
        const groups = left.concat(new Array(fill).fill('0'), right).map((g) => g.padStart(4, '0'));
        return groups.join('').split('').reverse().join('.') + '.ip6.arpa';
      }
      return s;
    }

    function querySyscallName(rrtype) {
      const s = String(rrtype || 'A');
      if (s.toUpperCase() === 'A') return 'queryA';
      return 'query' + s[0].toUpperCase() + s.slice(1).toLowerCase();
    }

    class Resolver {
      constructor(options) {
        const o = validateResolverOpts(options);
        this._timeout = o.timeout;
        this._tries = o.tries;
        this._servers = null;
        this._pending = new Set();
        this._cancelled = false;
        this._handle = {
          getServers: () => (this._servers || getDefaultServers()).slice(),
          setServers: (s) => this.setServers(s),
          cancel: () => this.cancel(),
        };
      }
      getServers() { const s = this._handle.getServers(); return Array.isArray(s) ? s : []; }
      setServers(servers) {
        if (this._pending.size > 0) {
          throw nodeErr('ERR_DNS_SET_SERVERS_FAILED', 'c-ares failed to set servers: "There are pending queries"');
        }
        this._servers = normalizeServers(servers);
      }
      setLocalAddress(ipv4, ipv6) {
        if (ipv4 === undefined && ipv6 === undefined) {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "ipv4" argument must be of type string. Received undefined', TypeError);
        }
        if (ipv4 !== undefined && typeof ipv4 !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "ipv4" argument must be of type string.', TypeError);
        }
        if (ipv6 !== undefined && typeof ipv6 !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "ipv6" argument must be of type string.', TypeError);
        }
        const checkIp = (ip) => (builtins.net && typeof builtins.net.isIP === 'function') ? builtins.net.isIP(ip) : 0;
        if (ipv6 === undefined) {
          const fam = checkIp(ipv4);
          if (fam !== 4 && fam !== 6) {
            throw nodeErr('ERR_INVALID_IP_ADDRESS', `Invalid IP address: ${ipv4}`);
          }
          if (fam === 4) this._localIpv4 = ipv4;
          else this._localIpv6 = ipv4;
        } else {
          if (ipv4 !== undefined && checkIp(ipv4) !== 4) {
            throw nodeErr('ERR_INVALID_IP_ADDRESS', `Invalid IPv4 address: ${ipv4}`);
          }
          if (checkIp(ipv6) !== 6) {
            throw nodeErr('ERR_INVALID_IP_ADDRESS', `Invalid IPv6 address: ${ipv6}`);
          }
          this._localIpv4 = ipv4;
          this._localIpv6 = ipv6;
        }
      }
      cancel() {
        this._cancelled = true;
        for (const fn of Array.from(this._pending)) fn();
        this._pending.clear();
      }
      _runQuery(hostname, rrtype, cb, syscallOverride, includeTtl) {
        if (typeof hostname !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "hostname" argument must be of type string.', TypeError);
        if (typeof cb !== 'function') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "callback" argument must be of type function.', TypeError);
        const _dnsAls = builtins && (builtins['node:async_hooks'] || builtins.async_hooks) && (builtins['node:async_hooks'] || builtins.async_hooks).AsyncLocalStorage;
        if (_dnsAls && typeof _dnsAls._hasActiveContext === 'function' && _dnsAls._hasActiveContext()) cb = _dnsAls.bind(cb);
        const syscall = syscallOverride || querySyscallName(rrtype);
        let done = false;
        let timer = null;
        let sock = null;
        let tcpSock = null;
        const cleanup = () => {
          this._pending.delete(onCancel);
          if (timer !== null) { clearTimeout(timer); timer = null; }
          if (sock) { try { sock.close(); } catch {} sock = null; }
          if (tcpSock) { try { tcpSock.destroy(); } catch {} tcpSock = null; }
        };
        const onCancel = () => {
          if (done) return;
          done = true;
          cleanup();
          const e = new Error(`${syscall} ECANCELLED ${hostname}`);
          e.code = 'ECANCELLED';
          e.syscall = syscall;
          e.hostname = hostname;
          setImmediate(() => cb(e));
        };
        this._pending.add(onCancel);
        const srv = (this._servers || getDefaultServers())[0] || '';
        const hostPortMatch = /^(\d+\.\d+\.\d+\.\d+):(\d+)$/.exec(srv)
          || /^\[([^\]]+)\]:(\d+)$/.exec(srv)
          || (/^(\d+\.\d+\.\d+\.\d+)$/.test(srv) ? [srv, srv, '53'] : null)
          || (srv.includes(':') && !srv.startsWith('[') ? [srv, srv, '53'] : null);
        if (hostPortMatch && builtins.dgram && typeof builtins.dgram.createSocket === 'function' && (!globalThis.Bun || !globalThis.Bun.dns || globalThis.Bun.dns.resolve === defaultBunResolve)) {
          const host = hostPortMatch[1];
          const port = Number(hostPortMatch[2]);
          const isV6 = host.includes(':');
          try {
            const queryDomain = syscall === 'getHostByAddr' ? ipToArpaDomain(hostname) : hostname;
            const encoded = encodeDnsQuery(queryDomain, rrtype);
            if (encoded.badName) {
              done = true;
              cleanup();
              const e = new Error(`${syscall} EBADNAME ${hostname}`);
              e.code = 'EBADNAME';
              e.syscall = syscall;
              e.hostname = hostname;
              setImmediate(() => cb(e));
              return;
            }
            const { id, packet } = encoded;
            sock = builtins.dgram.createSocket(isV6 ? 'udp6' : 'udp4');
            const finishDecoded = (decoded) => {
              if (done || !decoded) return;
              done = true;
              cleanup();
              if (decoded.badResp) {
                const e = new Error(`${syscall} EBADRESP ${hostname}`);
                e.code = 'EBADRESP';
                e.syscall = syscall;
                e.hostname = hostname;
                cb(e);
              } else if (decoded.errCode) {
                const e = new Error(`${syscall} ${decoded.errCode} ${hostname}`);
                e.code = decoded.errCode;
                e.syscall = syscall;
                e.hostname = hostname;
                cb(e);
              } else {
                cb(null, decoded.value);
              }
            };
            sock.on('message', (msg) => {
              if (done) return;
              const bufMsg = Buffer.isBuffer(msg) ? msg : Buffer.from(msg);
              const isTruncated = bufMsg.length >= 12 && ((bufMsg[2] & 0x02) !== 0) && bufMsg.readUInt16BE(0) === id;
              if (isTruncated && builtins.net && typeof builtins.net.createConnection === 'function') {
                if (sock) { try { sock.close(); } catch {} sock = null; }
                let tcpBuf = Buffer.alloc(0);
                tcpSock = builtins.net.createConnection({ host, port });
                tcpSock.on('connect', () => {
                  if (done || !tcpSock) return;
                  const framed = Buffer.alloc(2 + packet.length);
                  framed.writeUInt16BE(packet.length, 0);
                  packet.copy(framed, 2);
                  tcpSock.write(framed);
                });
                tcpSock.on('data', (chunk) => {
                  if (done) return;
                  const c = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
                  tcpBuf = tcpBuf.length === 0 ? c : Buffer.concat([tcpBuf, c]);
                  if (tcpBuf.length >= 2) {
                    const expectedLen = tcpBuf.readUInt16BE(0);
                    if (tcpBuf.length >= 2 + expectedLen) {
                      const respPayload = tcpBuf.subarray(2, 2 + expectedLen);
                      finishDecoded(decodeDnsResponse(respPayload, id, rrtype, includeTtl));
                    }
                  }
                });
                tcpSock.on('error', () => {
                  if (done) return;
                  done = true;
                  cleanup();
                  const e = new Error(`${syscall} ECONNREFUSED ${hostname}`);
                  e.code = 'ECONNREFUSED';
                  e.syscall = syscall;
                  e.hostname = hostname;
                  cb(e);
                });
                return;
              }
              finishDecoded(decodeDnsResponse(bufMsg, id, rrtype, includeTtl));
            });
            sock.send(packet, port, host, () => {});
            const ms = this._timeout >= 0 ? Math.max(this._timeout, 15) : 5000;
            timer = setTimeout(() => {
              if (done) return;
              done = true;
              cleanup();
              const e = new Error(`${syscall} ETIMEOUT ${hostname}`);
              e.code = 'ETIMEOUT';
              e.syscall = syscall;
              e.hostname = hostname;
              cb(e);
            }, ms);
            return;
          } catch {}
        }
        timer = setTimeout(async () => {
          this._pending.delete(onCancel);
          if (done) return;
          done = true;
          try {
            if (syscall === 'getHostByAddr' && (hostname === '127.0.0.1' || hostname === '::1') && (!globalThis.Bun || !globalThis.Bun.dns || globalThis.Bun.dns.resolve === defaultBunResolve)) {
              cb(null, ['localhost']);
              return;
            }
            const target = (globalThis.Bun && globalThis.Bun.dns && typeof globalThis.Bun.dns.resolve === 'function')
              ? globalThis.Bun.dns.resolve
              : bunDns.resolve;
            const res = await target(hostname, rrtype);
            cb(null, res);
          } catch (err) {
            if (err && typeof err === 'object') {
              const sc = syscall;
              if (!err.syscall) err.syscall = sc;
              if (!err.hostname) err.hostname = hostname;
              if (err.code && (!err.message || !err.message.startsWith(sc))) {
                err.message = `${sc} ${err.code} ${hostname}`;
              }
            }
            cb(err);
          }
        }, 15);
      }
      resolve(hostname, rrtype, cb) {
        const fmtDnsRecv = (v) => {
          if (v === null) return ' Received null';
          if (v === undefined) return ' Received undefined';
          if (typeof v === 'string') return ` Received type string ('${v}')`;
          if (typeof v === 'number' || typeof v === 'boolean') return ` Received type ${typeof v} (${v})`;
          if (Array.isArray(v)) return ' Received an instance of Array';
          if (typeof v === 'function') return ` Received function ${v.name}`;
          return ` Received an instance of ${(v && v.constructor && v.constructor.name) || 'Object'}`;
        };
        if (typeof hostname !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "hostname" argument must be of type string.${fmtDnsRecv(hostname)}`, TypeError);
        }
        if (typeof rrtype === 'function') { cb = rrtype; rrtype = 'A'; }
        else if (rrtype !== undefined && typeof rrtype !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "rrtype" argument must be of type string.${fmtDnsRecv(rrtype)}`, TypeError);
        }
        const rr = rrtype === undefined ? 'A' : rrtype;
        const VALID_RRTYPES = { A: 1, AAAA: 1, ANY: 1, CAA: 1, CNAME: 1, MX: 1, NAPTR: 1, NS: 1, PTR: 1, SOA: 1, SRV: 1, TLSA: 1, TXT: 1 };
        if (!Object.prototype.hasOwnProperty.call(VALID_RRTYPES, rr)) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'rrtype' is invalid. Received '${rr}'`, TypeError);
        }
        this._runQuery(hostname, rr, cb);
      }
      resolve4(hostname, opts, cb) {
        let ttl = false;
        if (typeof opts === 'function') cb = opts;
        else if (opts && typeof opts === 'object') ttl = !!opts.ttl;
        this._runQuery(hostname, 'A', cb, 'queryA', ttl);
      }
      resolve6(hostname, opts, cb) {
        let ttl = false;
        if (typeof opts === 'function') cb = opts;
        else if (opts && typeof opts === 'object') ttl = !!opts.ttl;
        this._runQuery(hostname, 'AAAA', cb, 'queryAaaa', ttl);
      }
      resolveAny(hostname, cb) { this._runQuery(hostname, 'ANY', cb, 'queryAny'); }
      resolveCaa(hostname, cb) { this._runQuery(hostname, 'CAA', cb, 'queryCaa'); }
      resolveCname(hostname, cb) { this._runQuery(hostname, 'CNAME', cb, 'queryCname'); }
      resolveMx(hostname, cb) { this._runQuery(hostname, 'MX', cb, 'queryMx'); }
      resolveNaptr(hostname, cb) { this._runQuery(hostname, 'NAPTR', cb, 'queryNaptr'); }
      resolveNs(hostname, cb) { this._runQuery(hostname, 'NS', cb, 'queryNs'); }
      resolvePtr(hostname, cb) { this._runQuery(hostname, 'PTR', cb, 'queryPtr'); }
      resolveSoa(hostname, cb) { this._runQuery(hostname, 'SOA', cb, 'querySoa'); }
      resolveSrv(hostname, cb) { this._runQuery(hostname, 'SRV', cb, 'querySrv'); }
      resolveTxt(hostname, cb) { this._runQuery(hostname, 'TXT', cb, 'queryTxt'); }
      reverse(ip, cb) { this._runQuery(ip, 'PTR', cb, 'getHostByAddr'); }
    }

    class PromisesResolver {
      constructor(options) {
        this._inner = new Resolver(options);
      }
      getServers() { return this._inner.getServers(); }
      setServers(s) { this._inner.setServers(s); }
      setLocalAddress(v4, v6) { this._inner.setLocalAddress(v4, v6); }
      cancel() { this._inner.cancel(); }
      _prom(method, ...args) {
        const fmtDnsRecv = (v) => {
          if (v === null) return ' Received null';
          if (v === undefined) return ' Received undefined';
          if (typeof v === 'string') return ` Received type string ('${v}')`;
          if (typeof v === 'number' || typeof v === 'boolean') return ` Received type ${typeof v} (${v})`;
          if (Array.isArray(v)) return ' Received an instance of Array';
          if (typeof v === 'function') return ` Received function ${v.name}`;
          return ` Received an instance of ${(v && v.constructor && v.constructor.name) || 'Object'}`;
        };
        const hostname = args[0];
        if (typeof hostname !== 'string') {
          throw nodeErr('ERR_INVALID_ARG_TYPE', `The "hostname" argument must be of type string.${fmtDnsRecv(hostname)}`, TypeError);
        }
        if (method === 'resolve' && args.length > 1 && args[1] !== undefined) {
          if (typeof args[1] !== 'string') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "rrtype" argument must be of type string.${fmtDnsRecv(args[1])}`, TypeError);
          }
          const VALID_RRTYPES = { A: 1, AAAA: 1, ANY: 1, CAA: 1, CNAME: 1, MX: 1, NAPTR: 1, NS: 1, PTR: 1, SOA: 1, SRV: 1, TLSA: 1, TXT: 1 };
          if (!Object.prototype.hasOwnProperty.call(VALID_RRTYPES, args[1])) {
            throw nodeErr('ERR_INVALID_ARG_VALUE', `The argument 'rrtype' is invalid. Received '${args[1]}'`, TypeError);
          }
        }
        return new Promise((resolve, reject) => {
          try {
            this._inner[method](...args, (err, res) => err ? reject(err) : resolve(res));
          } catch (err) {
            reject(err);
          }
        });
      }
      resolve(h, rr) { return rr !== undefined ? this._prom('resolve', h, rr) : this._prom('resolve', h); }
      resolve4(h, o) { return o !== undefined ? this._prom('resolve4', h, o) : this._prom('resolve4', h); }
      resolve6(h, o) { return o !== undefined ? this._prom('resolve6', h, o) : this._prom('resolve6', h); }
      resolveAny(h) { return this._prom('resolveAny', h); }
      resolveCaa(h) { return this._prom('resolveCaa', h); }
      resolveCname(h) { return this._prom('resolveCname', h); }
      resolveMx(h) { return this._prom('resolveMx', h); }
      resolveNaptr(h) { return this._prom('resolveNaptr', h); }
      resolveNs(h) { return this._prom('resolveNs', h); }
      resolvePtr(h) { return this._prom('resolvePtr', h); }
      resolveSoa(h) { return this._prom('resolveSoa', h); }
      resolveSrv(h) { return this._prom('resolveSrv', h); }
      resolveTxt(h) { return this._prom('resolveTxt', h); }
      reverse(ip) { return this._prom('reverse', ip); }
    }

    dnsMod.Resolver = Resolver;
    dnsPromises.Resolver = PromisesResolver;
    defaultResolver = new Resolver();
    defaultPromResolver = new PromisesResolver();
    const kDnsPromisifyCustom = Symbol.for('nodejs.util.promisify.custom');
    const dnsResolveMethods = ['resolve', 'resolve4', 'resolve6', 'resolveAny', 'resolveCaa', 'resolveCname', 'resolveMx', 'resolveNaptr', 'resolveNs', 'resolvePtr', 'resolveSoa', 'resolveSrv', 'resolveTxt', 'reverse'];
    for (let i = 0; i < dnsResolveMethods.length; i++) {
      const m = dnsResolveMethods[i];
      dnsMod[m] = defaultResolver[m].bind(defaultResolver);
      dnsPromises[m] = defaultPromResolver[m].bind(defaultPromResolver);
      Object.defineProperty(dnsMod[m], kDnsPromisifyCustom, { value: dnsPromises[m], configurable: true });
    }
    Object.defineProperty(dnsMod.lookup, kDnsPromisifyCustom, { value: dnsPromises.lookup, configurable: true });
    Object.defineProperty(dnsMod.lookupService, kDnsPromisifyCustom, { value: dnsPromises.lookupService, configurable: true });
    builtins['dns/promises'] = builtins['node:dns/promises'] = dnsPromises;
    void origDnsLookup;
  }

    if (builtins.dns) {
      if (typeof builtins.dns.lookup === 'function' && !builtins.dns.lookup[Symbol.for('nodejs.util.promisify.custom')]) {
        try {
          Object.defineProperty(builtins.dns.lookup, Symbol.for('nodejs.util.promisify.custom'), {
            value: builtins.dns.promises.lookup,
            configurable: true,
            writable: true,
            enumerable: false,
          });
        } catch {}
      }
      if (typeof builtins.dns.lookupService === 'function' && !builtins.dns.lookupService[Symbol.for('nodejs.util.promisify.custom')]) {
        try {
          Object.defineProperty(builtins.dns.lookupService, Symbol.for('nodejs.util.promisify.custom'), {
            value: builtins.dns.promises.lookupService,
            configurable: true,
            writable: true,
            enumerable: false,
          });
        } catch {}
      }
      if (typeof builtins.dns.resolveTlsa !== 'function') {
        builtins.dns.resolveTlsa = function resolveTlsa(hostname, cb) {
          if (typeof hostname !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "hostname" argument must be of type string.', TypeError);
          if (typeof cb !== 'function') {
            const rec = cb === undefined ? 'undefined' : (cb === null ? 'null' : `type ${typeof cb} (${String(cb)})`);
            throw nodeErr('ERR_INVALID_ARG_TYPE', `The "callback" argument must be of type function. Received ${rec}`, TypeError);
          }
          queueMicrotask(() => cb(nodeErr('ENODATA', `queryTlsa ENODATA ${hostname}`)));
        };
      }
      if (builtins.dns.promises && typeof builtins.dns.promises.resolveTlsa !== 'function') {
        builtins.dns.promises.resolveTlsa = async function resolveTlsa(hostname) {
          if (typeof hostname !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "hostname" argument must be of type string.', TypeError);
          throw nodeErr('ENODATA', `queryTlsa ENODATA ${hostname}`);
        };
      }
      if (builtins['node:dns'] && builtins['node:dns'] !== builtins.dns) {
        builtins['node:dns'].resolveTlsa = builtins.dns.resolveTlsa;
      }
      if (builtins['node:dns/promises'] && builtins.dns.promises) {
        builtins['node:dns/promises'].resolveTlsa = builtins.dns.promises.resolveTlsa;
      }
      if (builtins.dns.Resolver && builtins.dns.Resolver.prototype && typeof builtins.dns.Resolver.prototype.resolveTlsa !== 'function') {
        builtins.dns.Resolver.prototype.resolveTlsa = function resolveTlsa(hostname, cb) {
          return this.resolve(hostname, 'TLSA', cb);
        };
      }
      if (builtins.dns.promises && builtins.dns.promises.Resolver && builtins.dns.promises.Resolver.prototype && typeof builtins.dns.promises.Resolver.prototype.resolveTlsa !== 'function') {
        builtins.dns.promises.Resolver.prototype.resolveTlsa = function resolveTlsa(hostname) {
          return this.resolve(hostname, 'TLSA');
        };
      }
    }
  return {
    dns: builtins.dns,
    'node:dns': builtins['node:dns'],
    'dns/promises': builtins['dns/promises'],
    'node:dns/promises': builtins['node:dns/promises'],
  };
};
