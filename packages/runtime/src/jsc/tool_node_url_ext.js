// Lazy-loaded legacy node:url helpers (url.parse, url.format, url.resolve).
globalThis.__home_tool_init_url_ext = function(deps) {
  'use strict';
  const { urlApi, builtins, argError, formatReceivedType, qsParse, qsStringify } = deps;
  const out = {};
  // ---- node:url legacy helpers ----
  let emittedDep0170 = false;
  const BAD_IDNA_CHARS_RE = /[#%/:?@[\\\]^|]/;
  const LEGACY_AUTO_ESCAPE_RE = /[<> "`'\r\n\t{}|\\^]/g;
  const escapeLegacyUrlPart = (s) => s.replace(LEGACY_AUTO_ESCAPE_RE, (ch) => '%' + ch.charCodeAt(0).toString(16).toUpperCase().padStart(2, '0'));
  const wrapUrlObj = (props) => {
    const u = typeof urlApi.Url === 'function' ? new urlApi.Url() : {};
    return Object.assign(u, props);
  };
  out.parse = function parseUrl(urlStr, parseQueryString = false, slashesDenoteHost = false) {
    if (typeof urlStr !== 'string') {
      argError('ERR_INVALID_ARG_TYPE', 'The "url" argument must be of type string.' + formatReceivedType(urlStr));
    }
    urlStr = urlStr.replace(/^[\x00-\x20]+|[\x00-\x20]+$/g, '');
    // Check scheme://authority (and legacy http:\\host\path) edge cases before WHATWG URL parsing
    const schemeMatch = /^([a-zA-Z][a-zA-Z0-9+.-]*):([/\\]{2})/.exec(urlStr);
    const nonSlashSchemeMatch = !schemeMatch && /^([a-zA-Z][a-zA-Z0-9+.-]*):(.*)$/.exec(urlStr);
    if (nonSlashSchemeMatch) {
      const protoName = nonSlashSchemeMatch[1].toLowerCase();
      const protoLower = protoName + ':';
      const rest = nonSlashSchemeMatch[2];
      const isSlashProtoNoSlash = protoName === 'http' || protoName === 'https' || protoName === 'ws' || protoName === 'wss' || protoName === 'ftp' || protoName === 'gopher' || protoName === 'file';
      if (protoName === 'javascript') {
        const hIdx = rest.indexOf('#');
        const beforeHash = hIdx >= 0 ? rest.slice(0, hIdx) : rest;
        const hash = hIdx >= 0 ? rest.slice(hIdx) : null;
        const qIdx = beforeHash.indexOf('?');
        const pathname = (qIdx >= 0 ? beforeHash.slice(0, qIdx) : beforeHash) || null;
        const search = qIdx >= 0 ? beforeHash.slice(qIdx) : null;
        const queryRaw = search ? search.slice(1) : null;
        const pathOut = (pathname === null && search === null) ? null : (pathname || '') + (search || '');
        return wrapUrlObj({
          protocol: protoLower,
          slashes: null,
          auth: null,
          host: null,
          port: null,
          hostname: null,
          hash,
          search,
          query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
          pathname,
          path: pathOut,
          href: protoLower + rest,
        });
      }
      if (isSlashProtoNoSlash && !rest.startsWith('/') && !rest.startsWith('\\')) {
        const hIdx = rest.indexOf('#');
        const beforeHash = hIdx >= 0 ? rest.slice(0, hIdx) : rest;
        const hash = hIdx >= 0 ? escapeLegacyUrlPart(rest.slice(hIdx)) : null;
        const qIdx = beforeHash.indexOf('?');
        const beforeQuery = qIdx >= 0 ? beforeHash.slice(0, qIdx) : beforeHash;
        const search = qIdx >= 0 ? escapeLegacyUrlPart(beforeHash.slice(qIdx)) : null;
        const queryRaw = search ? search.slice(1) : null;
        const pathname = beforeQuery.length > 0 ? escapeLegacyUrlPart(beforeQuery) : null;
        const pathOut = (pathname === null && search === null) ? null : (pathname || '') + (search || '');
        const hrefOut = `${protoLower}${pathname || ''}${search || ''}${hash || ''}`;
        return wrapUrlObj({
          protocol: protoLower,
          slashes: null,
          auth: null,
          host: null,
          port: null,
          hostname: null,
          hash,
          search,
          query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
          pathname,
          path: pathOut,
          href: hrefOut,
        });
      }
      if (!isSlashProtoNoSlash) {
        const hIdx = rest.indexOf('#');
        const beforeHash = hIdx >= 0 ? rest.slice(0, hIdx) : rest;
        const hash = hIdx >= 0 ? escapeLegacyUrlPart(rest.slice(hIdx)) : null;
        const qIdx = beforeHash.indexOf('?');
        const beforeQuery = qIdx >= 0 ? beforeHash.slice(0, qIdx) : beforeHash;
        const search = qIdx >= 0 ? escapeLegacyUrlPart(beforeHash.slice(qIdx)) : null;
        const queryRaw = search ? search.slice(1) : null;
        let auth = null;
        let host = '';
        let port = null;
        let hostname = '';
        let pathname = null;
        if (beforeQuery.length === 0 || beforeQuery.startsWith('/')) {
          pathname = beforeQuery.length > 0 ? escapeLegacyUrlPart(beforeQuery) : null;
        } else {
          const slashIdx = beforeQuery.indexOf('/');
          const authority = slashIdx >= 0 ? beforeQuery.slice(0, slashIdx) : beforeQuery;
          pathname = slashIdx >= 0 ? escapeLegacyUrlPart(beforeQuery.slice(slashIdx)) : null;
          const atIdx = authority.lastIndexOf('@');
          const hostPort = atIdx >= 0 ? authority.slice(atIdx + 1) : authority;
          if (atIdx >= 0) auth = authority.slice(0, atIdx);
          if (hostPort.startsWith('[')) {
            const rb = hostPort.indexOf(']');
            if (rb > 0) {
              hostname = hostPort.slice(1, rb).toLowerCase();
              if (hostPort[rb + 1] === ':' && /^\d+$/.test(hostPort.slice(rb + 2))) {
                port = hostPort.slice(rb + 2);
              }
              host = port ? `[${hostname}]:${port}` : `[${hostname}]`;
            } else {
              hostname = hostPort.toLowerCase();
              host = hostname;
            }
          } else {
            const cIdx = hostPort.indexOf(':');
            if (cIdx >= 0 && /^\d+$/.test(hostPort.slice(cIdx + 1))) {
              hostname = hostPort.slice(0, cIdx).toLowerCase();
              port = hostPort.slice(cIdx + 1);
              host = `${hostname}:${port}`;
            } else {
              hostname = hostPort.toLowerCase();
              host = hostname;
            }
          }
        }
        const pathOut = (pathname === null && search === null) ? null : (pathname || '') + (search || '');
        const authOut = auth !== null ? `${encodeURIComponent(auth).replace(/%3A/i, ':')}@` : '';
        const hrefOut = `${protoLower}${authOut}${host}${pathname || ''}${search || ''}${hash || ''}`;
        return wrapUrlObj({
          protocol: protoLower,
          slashes: null,
          auth,
          host,
          port,
          hostname,
          hash,
          search,
          query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
          pathname,
          path: pathOut,
          href: hrefOut,
        });
      }
    }
    let parseInput = urlStr;
    let stripLeadingPathSlash = false;
    let clearOversizedHost = false;
    let explicitRawPort = null;
    let rawTailPath = null;
    let isIpv6SchemeHost = false;
    let literalIpv6Hostname = null;
    let literalAsciiHostname = null;
    if (schemeMatch) {
      const protoLower = schemeMatch[1].toLowerCase();
      const rest = urlStr.slice(schemeMatch[0].length);
      const isSlashProto = protoLower === 'http' || protoLower === 'https' || protoLower === 'ws' || protoLower === 'wss' || protoLower === 'ftp' || protoLower === 'file' || protoLower === 'gopher';
      // Check for @ before first /[/?#\\] so control chars in auth (e.g. \r\n\t) don't truncate auth early
      const pathDelimIdx = rest.search(isSlashProto ? /[/?#\\]/ : /[/?#]/);
      const prePath = pathDelimIdx === -1 ? rest : rest.slice(0, pathDelimIdx);
      const atBeforePath = prePath.lastIndexOf('@');
      let authEnd;
      if (atBeforePath >= 0) {
        const afterAtRest = rest.slice(atBeforePath + 1);
        const hostEndRel = afterAtRest.search(isSlashProto ? /[/?#;\\<> "`'{}|^]/ : /[/?#]/);
        authEnd = hostEndRel === -1 ? rest.length : atBeforePath + 1 + hostEndRel;
      } else {
        authEnd = rest.search(isSlashProto ? /[/?#;\\<> "`'\r\n\t{}|^]/ : /[/?#]/);
      }
      const rawAuthority = authEnd === -1 ? rest : rest.slice(0, authEnd);
      const authority = rawAuthority.replace(/[\r\n\t]/g, '');
      const tail = authEnd === -1 ? '' : rest.slice(authEnd);
      // Handle triple-slash empty authority (e.g. http:///g, http:///s//a/b/c, fred:///s//a/b/c, file:///etc/passwd)
      if (authority === '' && (tail === '' || tail.startsWith('/') || (isSlashProto && tail.startsWith('\\')))) {
        const hIdx = tail.indexOf('#');
        const beforeHash = hIdx === -1 ? tail : tail.slice(0, hIdx);
        const hash = hIdx === -1 ? null : escapeLegacyUrlPart(tail.slice(hIdx));
        const qIdx = beforeHash.indexOf('?');
        const rawP = qIdx === -1 ? beforeHash : beforeHash.slice(0, qIdx);
        const normP = isSlashProto ? rawP.replace(/\\/g, '/') : rawP;
        const pathname = normP ? escapeLegacyUrlPart(normP) : (isSlashProto ? '/' : null);
        const search = qIdx === -1 ? null : escapeLegacyUrlPart(beforeHash.slice(qIdx));
        const queryRaw = search ? search.slice(1) : null;
        const pathOut = pathname === null && search === null ? null : (pathname || '') + (search || '');
        return wrapUrlObj({
          protocol: protoLower + ':',
          slashes: true,
          auth: null,
          host: '',
          port: null,
          hostname: '',
          hash,
          search,
          query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
          pathname,
          path: pathOut,
          href: `${protoLower}://${pathname || ''}${search || ''}${hash || ''}`,
        });
      }
      if (/[^\x00-\x7F]/.test(tail)) {
        const hIdxR = tail.indexOf('#');
        const bhR = hIdxR === -1 ? tail : tail.slice(0, hIdxR);
        const qIdxR = bhR.indexOf('?');
        const pR = qIdxR === -1 ? bhR : bhR.slice(0, qIdxR);
        if (/[^\x00-\x7F]/.test(pR)) {
          rawTailPath = escapeLegacyUrlPart(isSlashProto ? pR.replace(/\\/g, '/') : pR);
        }
      }
      const atIdx0 = authority.lastIndexOf('@');
      const hostPort0 = atIdx0 !== -1 ? authority.slice(atIdx0 + 1) : authority;
      if (hostPort0.startsWith('[')) {
        isIpv6SchemeHost = true;
        const rb = hostPort0.indexOf(']');
        if (rb > 0) {
          literalIpv6Hostname = hostPort0.slice(1, rb).toLowerCase();
          if (hostPort0[rb + 1] === ':') {
            const rawPortStr = hostPort0.slice(rb + 2);
            if (/^\d+$/.test(rawPortStr)) explicitRawPort = rawPortStr;
          }
        }
      } else if (isSlashProto && hostPort0.includes(':')) {
        const cIdx = hostPort0.indexOf(':');
        const rawPortStr = hostPort0.slice(cIdx + 1);
        if (/^\d+$/.test(rawPortStr)) explicitRawPort = rawPortStr;
      }
      const hostOnly0 = hostPort0.startsWith('[')
        ? hostPort0
        : (hostPort0.includes(':') ? hostPort0.slice(0, hostPort0.indexOf(':')) : hostPort0);
      if (!hostPort0.startsWith('[') && hostOnly0.length > 0 && /^[\x21-\x7e]+$/.test(hostOnly0) && !hostOnly0.includes('%')) {
        literalAsciiHostname = hostOnly0.toLowerCase();
      }
      const nonNumericPort0 = !hostPort0.startsWith('[') && hostPort0.includes(':') && hostPort0.slice(hostPort0.indexOf(':') + 1).length > 0 && !/^\d+$/.test(hostPort0.slice(hostPort0.indexOf(':') + 1));
      if (nonNumericPort0) {
        if (!emittedDep0170 && globalThis.process && typeof globalThis.process.emitWarning === 'function') {
          emittedDep0170 = true;
          globalThis.process.emitWarning(
            `The URL ${urlStr} is invalid. Future versions of Node.js will throw an error.`,
            'DeprecationWarning',
            'DEP0170'
          );
        }
        const authPart0 = atIdx0 !== -1 ? authority.slice(0, atIdx0) : null;
        let decodedAuth0 = authPart0;
        if (decodedAuth0 !== null && decodedAuth0.includes('%')) {
          decodedAuth0 = decodeURIComponent(decodedAuth0);
        }
        const badPortTail = hostPort0.slice(hostPort0.indexOf(':')) + tail;
        const hIdx = badPortTail.indexOf('#');
        const beforeHash = hIdx === -1 ? badPortTail : badPortTail.slice(0, hIdx);
        const hash = hIdx === -1 ? null : escapeLegacyUrlPart(badPortTail.slice(hIdx));
        const qIdx = beforeHash.indexOf('?');
        const rawP = qIdx === -1 ? beforeHash : beforeHash.slice(0, qIdx);
        const pathname = '/' + escapeLegacyUrlPart(rawP);
        const search = qIdx === -1 ? null : escapeLegacyUrlPart(beforeHash.slice(qIdx));
        const queryRaw = search ? search.slice(1) : null;
        const hostnameOut0 = hostOnly0.toLowerCase();
        const fmtAuth0 = decodedAuth0 !== null ? encodeURIComponent(decodedAuth0).replace(/%3A/i, ':') + '@' : '';
        return wrapUrlObj({
          protocol: protoLower + ':',
          slashes: true,
          auth: decodedAuth0,
          host: hostnameOut0,
          port: null,
          hostname: hostnameOut0,
          hash,
          search,
          query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
          pathname,
          path: pathname + (search || ''),
          href: `${protoLower}://${fmtAuth0}${hostnameOut0}${pathname}${search || ''}${hash || ''}`,
        });
      }
      if (isSlashProto && hostOnly0.length > 255) {
        clearOversizedHost = true;
        const authPrefix = atIdx0 !== -1 ? authority.slice(0, atIdx0 + 1) : '';
        const normTail = tail.length > 0 && !/^[/?#\\]/.test(tail) ? '/' + tail : (tail || '/');
        parseInput = `${protoLower}://${authPrefix}placeholder.invalid${normTail}`;
      } else if (isSlashProto && (schemeMatch[2] !== '//' || rawAuthority !== authority || (tail.length > 0 && (!/^[/?#\\]/.test(tail) || /[<> "`'\r\n\t{}|\\^]/.test(tail))))) {
        if (tail.length > 0 && !/^[/?#\\]/.test(tail)) stripLeadingPathSlash = true;
        const normTail = tail.length > 0 && !/^[/?#\\]/.test(tail) ? '/' + tail : tail;
        const hashIdx = normTail.indexOf('#');
        const beforeHash = hashIdx === -1 ? normTail : normTail.slice(0, hashIdx);
        const hashPart = hashIdx === -1 ? '' : escapeLegacyUrlPart(normTail.slice(hashIdx));
        const qIdx = beforeHash.indexOf('?');
        const rawPath = (qIdx === -1 ? beforeHash : beforeHash.slice(0, qIdx)).replace(/\\/g, '/');
        const rawSearch = qIdx === -1 ? '' : beforeHash.slice(qIdx);
        const normAuth = atIdx0 !== -1
          ? encodeURIComponent(authority.slice(0, atIdx0)).replace(/%3A/gi, ':').replace(/%27/gi, "'") + '@' + hostPort0
          : hostPort0;
        parseInput = `${protoLower}://${normAuth}${escapeLegacyUrlPart(rawPath)}${escapeLegacyUrlPart(rawSearch)}${hashPart}`;
      }
      const atIdx = authority.lastIndexOf('@');
      const authPart = atIdx !== -1 ? authority.slice(0, atIdx) : null;
      const hostPort = atIdx !== -1 ? authority.slice(atIdx + 1) : authority;
      if (authPart !== null && authPart.includes('%')) {
        // Throws native URIError (without Node .code) on malformed percent-encoding
        decodeURIComponent(authPart);
      }
      if (hostPort.startsWith('[')) {
        const closeBracket = hostPort.indexOf(']');
        const v6 = closeBracket === -1 ? hostPort.slice(1) : hostPort.slice(1, closeBracket);
        const afterBracket = closeBracket === -1 ? '' : hostPort.slice(closeBracket + 1);
        const badAfter = afterBracket.length > 0 && (!afterBracket.startsWith(':') || (afterBracket.length > 1 && !/^\d+$/.test(afterBracket.slice(1))));
        if (closeBracket === -1 || v6.includes('\0') || /[^0-9a-fA-F:.]/.test(v6) || v6.includes(':::') || v6.split('::').length > 2 || badAfter) {
          const e = new TypeError(`Invalid URL`);
          e.code = 'ERR_INVALID_URL';
          e.input = urlStr;
          throw e;
        }
      } else {
        const colonIdx = hostPort.indexOf(':');
        const hostOnly = colonIdx === -1 ? hostPort : hostPort.slice(0, colonIdx);
        const portPart = colonIdx === -1 ? '' : hostPort.slice(colonIdx + 1);
        if (hostOnly) {
          for (let i = 0; i < hostOnly.length; i++) {
            const cc = hostOnly.charCodeAt(i);
            if (cc >= 0x80) {
              const cp = hostOnly.codePointAt(i);
              const ch = String.fromCodePoint(cp);
              if (cp === 0x00ad || BAD_IDNA_CHARS_RE.test(ch.normalize('NFKD'))) {
                const e = new TypeError('Invalid URL');
                e.code = 'ERR_INVALID_URL';
                e.input = urlStr;
                throw e;
              }
              if (cp > 0xffff) i++;
            }
          }
        }
        if (colonIdx !== -1 && portPart.length > 0 && !/^\d+$/.test(portPart)) {
          if (!emittedDep0170 && globalThis.process && typeof globalThis.process.emitWarning === 'function') {
            emittedDep0170 = true;
            globalThis.process.emitWarning(
              `The URL ${urlStr} is invalid. Future versions of Node.js will throw an error.`,
              'DeprecationWarning',
              'DEP0170'
            );
          }
        }
      }
    }
    if ((slashesDenoteHost || /^\/\/[^/?#]*@/.test(urlStr)) && urlStr.startsWith('//') && !schemeMatch) {
      const rest = urlStr.slice(2);
      const pathIdx = rest.search(/[/?#]/);
      const authority = pathIdx === -1 ? rest : rest.slice(0, pathIdx);
      const tail = pathIdx === -1 ? '' : rest.slice(pathIdx);
      const atIdx = authority.lastIndexOf('@');
      const auth = atIdx !== -1 ? authority.slice(0, atIdx) : null;
      const hostPort = atIdx !== -1 ? authority.slice(atIdx + 1) : authority;
      let hostname = hostPort.toLowerCase();
      let port = null;
      if (hostPort.startsWith('[')) {
        const rb = hostPort.indexOf(']');
        if (rb !== -1) {
          hostname = hostPort.slice(1, rb).toLowerCase();
          if (hostPort[rb + 1] === ':') port = hostPort.slice(rb + 2) || null;
        }
      } else {
        const ci = hostPort.indexOf(':');
        if (ci !== -1) {
          hostname = hostPort.slice(0, ci).toLowerCase();
          port = hostPort.slice(ci + 1) || null;
        }
      }
      const host = hostname ? (port ? `${hostname}:${port}` : hostname) : '';
      const hIdx = tail.indexOf('#');
      const beforeHash = hIdx === -1 ? tail : tail.slice(0, hIdx);
      const hash = hIdx === -1 ? null : tail.slice(hIdx);
      const qIdx = beforeHash.indexOf('?');
      const pathname = (qIdx === -1 ? beforeHash : beforeHash.slice(0, qIdx)) || null;
      const search = qIdx === -1 ? null : beforeHash.slice(qIdx);
      const queryRaw = search ? search.slice(1) : null;
      const pathOut = pathname === null && search === null ? null : (pathname || '') + (search || '');
      const hrefOut = `//${auth ? auth + '@' : ''}${host}${pathname || ''}${search || ''}${hash || ''}`;
      return wrapUrlObj({
        protocol: null, slashes: true, auth, host, port, hostname,
        hash, search, query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
        pathname, path: pathOut, href: hrefOut,
      });
    }
    const noSlashSchemeMatch = !schemeMatch && /^([a-zA-Z][a-zA-Z0-9+.-]*):(\/(?!\/).*)$/.exec(urlStr);
    if (noSlashSchemeMatch && /^(?:http|https|ws|wss|ftp|gopher|file)$/i.test(noSlashSchemeMatch[1])) {
      const proto = noSlashSchemeMatch[1].toLowerCase() + ':';
      const tail = escapeLegacyUrlPart(noSlashSchemeMatch[2]);
      const hIdx = tail.indexOf('#');
      const beforeHash = hIdx === -1 ? tail : tail.slice(0, hIdx);
      const hash = hIdx === -1 ? null : tail.slice(hIdx);
      const qIdx = beforeHash.indexOf('?');
      const pathname = (qIdx === -1 ? beforeHash : beforeHash.slice(0, qIdx)) || null;
      const search = qIdx === -1 ? null : beforeHash.slice(qIdx);
      const queryRaw = search ? search.slice(1) : null;
      const pathOut = pathname === null && search === null ? null : (pathname || '') + (search || '');
      return wrapUrlObj({
        protocol: proto, slashes: null, auth: null, host: null, port: null, hostname: null,
        hash, search, query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
        pathname, path: pathOut, href: proto + tail,
      });
    }
    const URLCtor = urlApi.URL || globalThis.URL;
    let parsed;
    try {
      parsed = new URLCtor(parseInput);
    } catch {
      const escaped = escapeLegacyUrlPart(urlStr);
      const qIdx = escaped.indexOf('?');
      const hIdx = escaped.indexOf('#');
      const endPath = qIdx >= 0 ? qIdx : (hIdx >= 0 ? hIdx : escaped.length);
      const pathname = escaped.slice(0, endPath) || null;
      const hash = hIdx >= 0 ? escaped.slice(hIdx) : null;
      const search = qIdx >= 0 ? escaped.slice(qIdx, hIdx >= 0 ? hIdx : escaped.length) : null;
      const queryRaw = search ? search.slice(1) : null;
      const pathOut = pathname === null && search === null ? null : (pathname || '') + (search || '');
      return wrapUrlObj({
        protocol: null, slashes: null, auth: null, host: null, port: null, hostname: null,
        hash, search, query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
        pathname, path: pathOut, href: escaped,
      });
    }
    const rawBeforeHash = parseInput.split('#')[0];
    const hasBareQ = !parsed.search && rawBeforeHash.includes('?');
    const searchOut = parsed.search || (hasBareQ ? '?' : null);
    const queryRaw = parsed.search ? parsed.search.slice(1) : (hasBareQ ? '' : null);
    const rawAuth = (parsed.username || parsed.password)
      ? (parsed.password ? `${parsed.username}:${parsed.password}` : parsed.username)
      : null;
    let auth = rawAuth;
    if (auth !== null && auth.includes('%')) {
      try { auth = decodeURIComponent(auth); } catch {}
    }
    let pathnameOut = stripLeadingPathSlash && parsed.pathname.startsWith('/')
      ? parsed.pathname.slice(1)
      : parsed.pathname;
    if (rawTailPath !== null && pathnameOut !== rawTailPath) {
      pathnameOut = rawTailPath;
    }
    const hasSlashes = parseInput.includes('://');
    if (hasSlashes && isIpv6SchemeHost && (!pathnameOut || pathnameOut === '')) {
      pathnameOut = '/';
    }
    const pathOut = pathnameOut ? pathnameOut + (searchOut || '') : (searchOut || null);
    let hrefOut = hasBareQ ? (parsed.href.includes('#') ? parsed.href.replace('#', '?#') : parsed.href + '?') : parsed.href;
    if (rawTailPath !== null && parsed.pathname && parsed.pathname !== rawTailPath && hrefOut.includes(parsed.pathname)) {
      hrefOut = hrefOut.replace(parsed.pathname, rawTailPath);
    }
    if (hasSlashes && isIpv6SchemeHost && !parsed.pathname && pathnameOut === '/' && !hrefOut.endsWith('/')) {
      hrefOut = hrefOut + '/';
    }
    if (clearOversizedHost) {
      hrefOut = hrefOut.replace('placeholder.invalid', '');
    }
    if (auth !== null && rawAuth !== null && rawAuth !== auth && hrefOut.includes(`${rawAuth}@`)) {
      const fmtAuth = encodeURIComponent(auth).replace(/%3A/gi, ':').replace(/%27/gi, "'");
      hrefOut = hrefOut.replace(`${rawAuth}@`, `${fmtAuth}@`);
    }
    let hostnameOut = clearOversizedHost ? '' : (parsed.hostname || (hasSlashes ? '' : null));
    if (typeof hostnameOut === 'string' && hostnameOut.startsWith('[') && hostnameOut.endsWith(']')) {
      hostnameOut = hostnameOut.slice(1, -1);
    }
    let portOut = clearOversizedHost ? null : (parsed.port || explicitRawPort || null);
    let hostOut = clearOversizedHost ? '' : (parsed.host || (hasSlashes ? '' : null));
    if (!clearOversizedHost && literalIpv6Hostname !== null) {
      const oldHost = parsed.host;
      hostnameOut = literalIpv6Hostname;
      hostOut = portOut ? `[${literalIpv6Hostname}]:${portOut}` : `[${literalIpv6Hostname}]`;
      if (oldHost && oldHost !== hostOut && hrefOut.includes(oldHost)) {
        hrefOut = hrefOut.replace(oldHost, hostOut);
      }
    } else if (!clearOversizedHost && literalAsciiHostname !== null && hostnameOut && hostnameOut !== literalAsciiHostname && /^\d+\.\d+\.\d+\.\d+$/.test(hostnameOut)) {
      const oldHost = parsed.host;
      hostnameOut = literalAsciiHostname;
      hostOut = portOut ? `${literalAsciiHostname}:${portOut}` : literalAsciiHostname;
      if (oldHost && oldHost !== hostOut && hrefOut.includes(oldHost)) {
        hrefOut = hrefOut.replace(oldHost, hostOut);
      }
    } else if (!clearOversizedHost && !parsed.port && explicitRawPort && hostOut) {
      hostOut = `${hostOut}:${explicitRawPort}`;
      const authPart = rawAuth !== null ? `${rawAuth}@` : '';
      const beforeHost = `${parsed.protocol}//${authPart}${parsed.host}`;
      if (hrefOut.startsWith(beforeHost)) {
        hrefOut = `${parsed.protocol}//${authPart}${hostOut}${hrefOut.slice(beforeHost.length)}`;
      }
    }
    return wrapUrlObj({
      protocol: parsed.protocol,
      slashes: hasSlashes ? true : null,
      auth,
      host: hostOut,
      port: portOut,
      hostname: hostnameOut,
      hash: parsed.hash || null,
      search: searchOut,
      query: parseQueryString ? qsParse(queryRaw || '') : queryRaw,
      pathname: pathnameOut || null,
      path: pathOut,
      href: hrefOut,
    });
  };
  out.format = function formatUrl(urlObj, options) {
    if (typeof urlObj === 'string') urlObj = urlApi.parse(urlObj);
    if (urlObj === null || typeof urlObj !== 'object') {
      argError('ERR_INVALID_ARG_TYPE', 'The "urlObject" argument must be one of type Object or string.' + formatReceivedType(urlObj));
    }
    const URLCtor = urlApi.URL || globalThis.URL;
    if (URLCtor && urlObj instanceof URLCtor) {
      if (options && (typeof options !== 'object' || Array.isArray(options))) {
        argError('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.' + formatReceivedType(options));
      }
      const opts = (options && typeof options === 'object') ? options : {};
      const auth = (opts.auth === undefined || opts.auth === null) ? true : Boolean(opts.auth);
      const fragment = (opts.fragment === undefined || opts.fragment === null) ? true : Boolean(opts.fragment);
      const search = (opts.search === undefined || opts.search === null) ? true : Boolean(opts.search);
      const unicode = Boolean(opts.unicode);
      const rawHref = urlObj.href || '';
      if (auth && fragment && search && !unicode) return rawHref;
      const hashIdx = rawHref.indexOf('#');
      const rawHash = hashIdx !== -1 ? rawHref.slice(hashIdx) : '';
      const beforeHash = hashIdx !== -1 ? rawHref.slice(0, hashIdx) : rawHref;
      const qIdx = beforeHash.indexOf('?');
      const rawSearch = qIdx !== -1 ? beforeHash.slice(qIdx) : '';
      let out = urlObj.protocol || '';
      const hasAuthority = Boolean(urlObj.host || urlObj.hostname || urlObj.username || urlObj.password || urlObj.protocol === 'file:');
      if (hasAuthority && rawHref.startsWith(out + '//')) out += '//';
      if (auth && (urlObj.username || urlObj.password)) {
        out += urlObj.username || '';
        if (urlObj.password) out += ':' + urlObj.password;
        out += '@';
      }
      if (urlObj.hostname) {
        const isIpv6 = urlObj.hostname.startsWith('[');
        const host = (unicode && !isIpv6 && typeof urlApi.domainToUnicode === 'function')
          ? urlApi.domainToUnicode(urlObj.hostname)
          : urlObj.hostname;
        out += host;
        if (urlObj.port) out += ':' + urlObj.port;
      } else if (urlObj.host) {
        out += urlObj.host;
      }
      out += urlObj.pathname || '';
      if (search && rawSearch) out += rawSearch;
      if (fragment && rawHash) out += rawHash;
      return out;
    }
    const proto = urlObj.protocol ? (urlObj.protocol.endsWith(':') ? urlObj.protocol : urlObj.protocol + ':') : '';
    const isSlashProto = /^(?:http|https|ws|wss|ftp|gopher|file):$/i.test(proto);
    const slashes = urlObj.slashes || (isSlashProto && ((proto.toLowerCase() === 'file:' && urlObj.slashes !== null && urlObj.slashes !== false) || (urlObj.host !== undefined && urlObj.host !== null) || (urlObj.hostname !== undefined && urlObj.hostname !== null))) ? '//' : '';
    const auth = urlObj.auth ? encodeURIComponent(String(urlObj.auth)).replace(/%3A/gi, ':') + '@' : '';
    let fmtHostname = urlObj.hostname || '';
    if (fmtHostname.includes(':') && !fmtHostname.startsWith('[')) fmtHostname = `[${fmtHostname}]`;
    const host = urlObj.host || (fmtHostname ? fmtHostname + (urlObj.port ? ':' + urlObj.port : '') : '');
    let pathname = urlObj.pathname || '';
    if (pathname && pathname[0] !== '/' && (host || slashes)) pathname = '/' + pathname;
    if (pathname) pathname = pathname.replace(/#/g, '%23').replace(/\?/g, '%3F');
    let search = urlObj.search ? (urlObj.search.startsWith('?') ? urlObj.search : '?' + urlObj.search)
      : (urlObj.query && typeof urlObj.query === 'object' ? '?' + qsStringify(urlObj.query) : (typeof urlObj.query === 'string' ? '?' + urlObj.query : ''));
    if (search) search = search.replace(/#/g, '%23');
    const hash = urlObj.hash ? (urlObj.hash.startsWith('#') ? urlObj.hash : '#' + urlObj.hash) : '';
    return proto + slashes + auth + host + pathname + search + hash;
  };
  out.resolve = function resolveUrl(from, to) {
    if (typeof from !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "from" argument must be of type string.');
    if (typeof to !== 'string') argError('ERR_INVALID_ARG_TYPE', 'The "to" argument must be of type string.');
    const URLCtor = urlApi.URL || globalThis.URL;
    const fromSchemeM = /^([a-zA-Z][a-zA-Z0-9+.-]*):(.*)$/.exec(from);
    if (fromSchemeM) {
      const fromProto = fromSchemeM[1].toLowerCase() + ':';
      const fromRest = fromSchemeM[2];
      const toSchemeM = /^([a-zA-Z][a-zA-Z0-9+.-]*):(.*)$/.exec(to);
      // Legacy RFC 2396 opaque-scheme resolution (e.g. foo:a/b, zz:abc, mailto:local, file:/a/b)
      if (!fromRest.startsWith('//')) {
        const protoOut = fromProto;
        if (to === '') return from.split('#')[0];
        if (toSchemeM) {
          const toProto = toSchemeM[1].toLowerCase() + ':';
          if (toProto !== fromProto) return to;
          const toRest = toSchemeM[2];
          if (toRest.startsWith('//')) return toProto + toRest;
          to = toRest;
        }
        if (to.startsWith('//')) return fromProto + to;
        if (to.startsWith('#')) {
          return from.split('#')[0] + to;
        }
        if (to.startsWith('?')) {
          return from.split(/[?#]/)[0] + to;
        }
        const fromPath = fromRest.split(/[?#]/)[0];
        const toHashIdx = to.indexOf('#');
        const toQueryIdx = to.indexOf('?');
        const toSuffixIdx = toQueryIdx >= 0 && (toHashIdx < 0 || toQueryIdx < toHashIdx) ? toQueryIdx : toHashIdx;
        const toPath = toSuffixIdx >= 0 ? to.slice(0, toSuffixIdx) : to;
        const toSuffix = toSuffixIdx >= 0 ? to.slice(toSuffixIdx) : '';
        const isAbs = toPath.startsWith('/') || fromPath.startsWith('/');
        const baseSegs = toPath.startsWith('/') ? [] : fromPath.split('/');
        if (!toPath.startsWith('/')) baseSegs.pop();
        const relSegs = toPath.split('/');
        const trailingSlash = toPath.endsWith('/') || toPath === '.' || toPath === '..' || toPath.endsWith('/.') || toPath.endsWith('/..');
        const out = [];
        for (let si = 0; si < baseSegs.length + relSegs.length; si++) {
          const s = si < baseSegs.length ? baseSegs[si] : relSegs[si - baseSegs.length];
          if (s === '.') continue;
          if (s === '') {
            // Preserve internal empty segment when relative path starts with .// (e.g. f:/a + .//g => f://g)
            if (si >= baseSegs.length && toPath.startsWith('.//') && out.length === 0) out.push('');
            continue;
          }
          if (s === '..') {
            if (out.length > 0) out.pop();
          } else {
            out.push(s);
          }
        }
        let joined = out.join('/');
        if (isAbs && joined.length > 0) joined = '/' + joined;
        else if (isAbs && trailingSlash) joined = '/';
        if (trailingSlash && joined.length > 0 && !joined.endsWith('/')) joined += '/';
        return protoOut + joined + toSuffix;
      }
      // Triple-slash empty-authority resolution (e.g. http:///s//a/b/c, fred:///s//a/b/c)
      if (fromRest.startsWith('///') && fromProto !== 'file:') {
        if (to === '') return from.split('#')[0];
        if (toSchemeM) {
          const toProto = toSchemeM[1].toLowerCase() + ':';
          if (toProto !== fromProto) return to;
          const toRest = toSchemeM[2];
          if (toRest.startsWith('//')) return to;
          to = toRest;
        }
        if (to.startsWith('///')) return fromProto + to;
        if (to.startsWith('//')) {
          const isSpecialSlash = /^(?:http|https|ws|wss|ftp|gopher):$/.test(fromProto);
          if (isSpecialSlash && !/^\/\/[^/?#]+\//.test(to)) return `${fromProto}${to}/`;
          return fromProto + to;
        }
        if (to.startsWith('#')) {
          if (fromProto === 'file:' && fromRest.startsWith('/')) return 'file://' + fromRest.split('#')[0] + to;
          return from.split('#')[0] + to;
        }
        if (to.startsWith('?')) return from.split(/[?#]/)[0] + to;
        const fromPath = fromRest.slice(2).split(/[?#]/)[0];
        const toHashIdx = to.indexOf('#');
        const toQueryIdx = to.indexOf('?');
        const toSuffixIdx = toQueryIdx >= 0 && (toHashIdx < 0 || toQueryIdx < toHashIdx) ? toQueryIdx : toHashIdx;
        const toPath = toSuffixIdx >= 0 ? to.slice(0, toSuffixIdx) : to;
        const toSuffix = toSuffixIdx >= 0 ? to.slice(toSuffixIdx) : '';
        if (toPath.startsWith('/')) {
          const segs = toPath.split('/');
          const out = [''];
          for (let i = 1; i < segs.length; i++) {
            const s = segs[i];
            if (s === '.') continue;
            if (s === '..') { if (out.length > 1) out.pop(); }
            else out.push(s);
          }
          return fromProto + '//' + out.join('/') + toSuffix;
        }
        const baseSegs = fromPath.split('/');
        baseSegs.pop();
        const relSegs = toPath.split('/');
        const trailingSlash = toPath.endsWith('/') || toPath === '.' || toPath === '..' || toPath.endsWith('/.') || toPath.endsWith('/..');
        const out = baseSegs.slice();
        for (let i = 0; i < relSegs.length; i++) {
          const s = relSegs[i];
          if (s === '.') continue;
          if (s === '..') {
            if (out.length > 1) out.pop();
          } else if (s === '' && i === relSegs.length - 1) {
            continue;
          } else {
            out.push(s);
          }
        }
        if (trailingSlash) out.push('');
        let joined = out.join('/');
        if (!joined.startsWith('/')) joined = '/' + joined;
        return fromProto + '//' + joined + toSuffix;
      }
      if (toSchemeM && !toSchemeM[2].startsWith('//')) {
        const toProto = toSchemeM[1].toLowerCase() + ':';
        if (toProto === fromProto && /^(?:http|https|ws|wss|ftp|gopher|file):$/.test(toProto)) {
          to = toSchemeM[2];
        } else if (toProto !== fromProto && /^(?:http|https|ws|wss|ftp|gopher):$/.test(toProto)) {
          const rest = toSchemeM[2];
          if (rest === '' || rest.startsWith('#') || rest.startsWith('?')) return `${toProto}///${rest}`;
          if (rest.startsWith('/')) return `${toProto}//${rest.slice(1)}`;
        }
      }
      try {
        const resUrl = new URLCtor(to, from);
        // Legacy Node url.resolve preserves base auth when resolving absolute URL with same protocol & host and no auth
        if (toSchemeM && !resUrl.username && !resUrl.password) {
          try {
            const fromUrl = new URLCtor(from);
            if ((fromUrl.username || fromUrl.password) && fromUrl.protocol === resUrl.protocol && fromUrl.host === resUrl.host) {
              resUrl.username = fromUrl.username;
              resUrl.password = fromUrl.password;
            }
          } catch {}
        }
        return resUrl.href;
      } catch {
        return to || from;
      }
    }
    if (!from.startsWith('/') && !to.startsWith('/') && !/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(to)) {
      if (to === '') return from;
      if (to.startsWith('#')) return from.split('#')[0] + to;
      if (to.startsWith('?')) return from.split(/[?#]/)[0] + to;
      const fromPath = from.split(/[?#]/)[0];
      const toHashIdx = to.indexOf('#');
      const toQueryIdx = to.indexOf('?');
      const toSuffixIdx = toQueryIdx >= 0 && (toHashIdx < 0 || toQueryIdx < toHashIdx) ? toQueryIdx : toHashIdx;
      const toPath = toSuffixIdx >= 0 ? to.slice(0, toSuffixIdx) : to;
      const toSuffix = toSuffixIdx >= 0 ? to.slice(toSuffixIdx) : '';
      const baseSegs = fromPath.split('/');
      baseSegs.pop();
      const relSegs = toPath.split('/');
      const trailingSlash = toPath.endsWith('/') || toPath === '.' || toPath === '..' || toPath.endsWith('/.') || toPath.endsWith('/..');
      const out = [];
      for (const s of baseSegs.concat(relSegs)) {
        if (s === '' || s === '.') continue;
        if (s === '..') {
          if (out.length > 0 && out[out.length - 1] !== '..') out.pop();
          else out.push('..');
        } else {
          out.push(s);
        }
      }
      let joined = out.join('/');
      if (trailingSlash && joined.length > 0 && !joined.endsWith('/')) joined += '/';
      return joined + toSuffix;
    }
    const SENTINEL = 'http://__home_rel_resolve__.invalid';
    const base = from.startsWith('/') ? `${SENTINEL}${from}` : `${SENTINEL}/${from}`;
    const resolved = new URLCtor(to, base).href;
    if (resolved.startsWith(SENTINEL)) {
      const rel = resolved.slice(SENTINEL.length);
      return from.startsWith('/') ? rel : (rel.startsWith('/') ? rel.slice(1) : rel);
    }
    return resolved;
  };

  return out;
};
