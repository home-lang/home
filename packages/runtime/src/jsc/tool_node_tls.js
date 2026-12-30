// Lazy-loaded node:tls, node:https, _tls_common, _tls_wrap, after Bun's src/js/node/tls.ts and Node's lib/_tls_wrap.js.
//
// tool_tls_engine.zig speaks the protocol in memory, and here its bytes meet a stream: a `Connection` takes what comes
// over a net.Socket, or any other Duplex, to the engine, and back. A TLSSocket is a net.Socket without a descriptor of
// its own, whose reads and writes go through such a connection.
globalThis.__home_tool_init_tls = function(deps) {
  'use strict';
  const { builtins, Buffer, EventEmitter, nodeErr } = deps;
  const native = globalThis.__home_tool_tls_native;
  delete globalThis.__home_tool_tls_native;
  const net = builtins.net;
  const { process } = globalThis;
  const { Socket: NetSocket, Server: NetServer, isIP } = net;
  const nextTick = (callback, ...args) => process.nextTick(callback, ...args);
  const inspect = (value, options) => builtins.util.inspect(value, options);
  const idnaToASCII = domain => builtins.url.domainToASCII(domain);
  const fs = {
    readFileSync: path => builtins.fs.readFileSync(path),
    appendFileSync: (path, data, options) => builtins.fs.appendFileSync(path, data, options),
  };
  const codedError = (Class, code, message) => nodeErr(code, message, Class);
  /** The bytes of a Blob, or of the file behind a BunFile; undefined if `value` is neither. */
  function blobBytes(value) {
    if (value === null || typeof value !== 'object') return undefined;
    if (value._bytes instanceof Uint8Array) return value._bytes;
    if (typeof value.name === 'string' && typeof value.arrayBuffer === 'function' && typeof value.exists === 'function') return fs.readFileSync(value.name);
    return undefined;
  }
  class ConnResetException extends Error {
    constructor(message) {
      super(message);
      this.code = 'ECONNRESET';
    }
    get ['constructor']() { return Error; }
  }

  // Errors and validators

  function describe(value) {
    if (value === null || value === undefined) return String(value);
    switch (typeof value) {
      case 'number': case 'boolean': return `type ${typeof value} (${Object.is(value, -0) ? '-0' : value})`;
      case 'bigint': return `type bigint (${value}n)`;
      case 'symbol': return `type symbol (${String(value)})`;
      case 'function': return `function ${value.name}`;
      case 'string': return `type string (${inspect(value.length > 28 ? `${value.slice(0, 25)}...` : value)})`;
    }
    const { constructor } = value;
    return constructor?.name ? `an instance of ${constructor.name}` : inspect(value, { depth: -1 });
  }
  const kindOf = name => (name.includes('.') ? 'property' : 'argument');
  const invalidArgument = message => codedError(TypeError, 'ERR_INVALID_ARG_TYPE', message);
  /** `expected` is a type, or the start of several with the last one after "or". */
  const wrongType = (name, expected, value) =>
    invalidArgument(`The "${name}" ${kindOf(name)} must be ${expected.includes(' ') ? expected : `of type ${expected}`}. Received ${describe(value)}`);
  const wrongValue = (name, value, reason = 'is invalid') =>
    codedError(TypeError, 'ERR_INVALID_ARG_VALUE', `The ${kindOf(name)} '${name}' ${reason}. Received ${inspect(value)}`);
  const outOfRange = (name, range, value) =>
    codedError(RangeError, 'ERR_OUT_OF_RANGE', `The value of "${name}" is out of range. It must be ${range}. Received ${typeof value === 'number' ? value : inspect(value)}`);

  const bufferTypes = 'an instance of Buffer, TypedArray, or DataView';
  function validateFunction(value, name) {
    if (typeof value !== 'function') throw wrongType(name, 'function', value);
  }
  function validateString(value, name) {
    if (typeof value !== 'string') throw wrongType(name, 'string', value);
  }
  function validateBuffer(value, name) {
    if (!ArrayBuffer.isView(value)) throw wrongType(name, bufferTypes, value);
  }
  function validateInteger(value, name, min, max) {
    if (typeof value !== 'number') throw wrongType(name, 'number', value);
    if (!Number.isInteger(value)) throw outOfRange(name, 'an integer', value);
    if (value < min || value > max) throw outOfRange(name, `>= ${min} && <= ${max}`, value);
  }

  /** `text` is one of OpenSSL's, `error:0b000074:library:function:REASON`, or says no more than itself. */
  function opensslError(text, code) {
    const error = new Error(text);
    const match = /^error:[0-9a-f]+:([^:]*):([^:]*):(.+)$/.exec(text);
    if (match) Object.assign(error, { library: match[1], function: match[2], reason: match[3] });
    if (code) error.code = code;
    return error;
  }
  const contextErrorCodes = { __proto__: null, 'Invalid CA': 'ERR_BORINGSSL', 'Failed to parse CRL': 'ERR_CRYPTO_OPERATION_FAILED', 'Failed to set ECDH curve': 'ERR_CRYPTO_OPERATION_FAILED' };
  function contextError(text) {
    const reason = /:([A-Z0-9_]+)$/.exec(text)?.[1];
    if (reason === undefined) return opensslError(text, contextErrorCodes[text]);
    return opensslError(text, `ERR_${/^error:10/.test(text) ? 'SSL' : 'OSSL'}_${/^error:0b/.test(text) ? 'X509_' : /^error:09/.test(text) ? 'PEM_' : /^error:0c/.test(text) ? 'ASN1_' : /^error:06/.test(text) ? 'EVP_' : ''}${reason}`);
  }

  /** Why a handshake failed: what the engine says of the protocol, or that the peer went away. */
  function tlsHandshakeError(cause) {
    const code = cause?.code;
    if (!code || code === 'ECONNRESET') return new ConnResetException('socket hang up');
    const text = /^error:/.test(cause.message) ? cause.message : cause.reason || cause.message || 'TLS handshake failed';
    const reason = /^error:[0-9a-f]+:[^:]*:[^:]*:(.+)$/.exec(text)?.[1];
    return opensslError(text, reason ? `ERR_SSL_${reason}` : code);
  }

  // What `createSecureContext` takes

  const versions = { __proto__: null, 'TLSv1': 0x301, 'TLSv1.1': 0x302, 'TLSv1.2': 0x303, 'TLSv1.3': 0x304 };
  const versionNumber = name => versions[name] ?? 0;
  const versionName = number => Object.keys(versions).find(name => versions[name] === number);

  const secureProtocols = /^(?:TLS|SSLv23|TLSv1|TLSv1_1|TLSv1_2)_(?:client_|server_)?method$/;
  function validateSecureProtocol(secureProtocol, minVersion, maxVersion) {
    if (secureProtocol === undefined || secureProtocol === null) return;
    if (secureProtocol) for (const version of [minVersion, maxVersion]) {
      if (version != null) {
        throw codedError(TypeError, 'ERR_TLS_PROTOCOL_VERSION_CONFLICT', `TLS protocol version ${JSON.stringify(version)} conflicts with secureProtocol ${JSON.stringify(secureProtocol)}`);
      }
    }
    validateString(secureProtocol, 'options.secureProtocol');
    let message;
    if (secureProtocol.startsWith('SSLv2_')) message = 'SSLv2 methods disabled';
    else if (secureProtocol.startsWith('SSLv3_')) message = 'SSLv3 methods disabled';
    else if (!secureProtocols.test(secureProtocol)) message = `Unknown method: ${secureProtocol}`;
    if (message !== undefined) throw codedError(TypeError, 'ERR_TLS_INVALID_PROTOCOL_METHOD', message);
  }
  /** The one version that a `secureProtocol` is for, or null. */
  function protocolVersion(secureProtocol) {
    const match = typeof secureProtocol === 'string' && /^TLSv1(?:_([12]))?_/.exec(secureProtocol);
    return match ? 0x301 + Number(match[1] ?? 0) : null;
  }

  const ecdhGroups = new Set(['P-256', 'prime256v1', 'P-384', 'secp384r1', 'P-521', 'secp521r1', 'X25519', 'x25519', 'X25519MLKEM768', 'MLKEM1024']);
  const isSet = value => value !== undefined && value !== null;
  const wrongEngine = () => codedError(Error, 'ERR_CRYPTO_CUSTOM_ENGINE_NOT_SUPPORTED', 'Custom engines not supported by this OpenSSL');

  function validateSecureContextOptions(options) {
    const { ciphers, key, passphrase, ecdhCurve, minVersion, maxVersion, privateKeyIdentifier, privateKeyEngine, sessionTimeout, sigalgs, ticketKeys, clientCertEngine } = options;
    validateSecureProtocol(options.secureProtocol, minVersion, maxVersion);
    if (isSet(ciphers)) validateString(ciphers, 'options.ciphers');
    if (isSet(passphrase)) validateString(passphrase, 'options.passphrase');
    if (isSet(sigalgs)) {
      validateString(sigalgs, 'options.sigalgs');
      if (sigalgs === '') throw wrongValue('options.sigalgs', sigalgs);
    }
    const textOrNothing = 'of type string, null, or undefined';
    if (isSet(privateKeyIdentifier)) {
      if (!isSet(privateKeyEngine)) throw wrongValue('options.privateKeyEngine', privateKeyEngine);
      if (key) throw wrongValue('options.privateKeyIdentifier', privateKeyIdentifier);
      if (typeof privateKeyIdentifier !== 'string') throw wrongType('options.privateKeyIdentifier', textOrNothing, privateKeyIdentifier);
      if (typeof privateKeyEngine !== 'string') throw wrongType('options.privateKeyEngine', textOrNothing, privateKeyEngine);
      throw wrongEngine();
    }
    if (ecdhCurve !== undefined) {
      validateString(ecdhCurve, 'options.ecdhCurve');
      if (ecdhCurve !== 'auto' && !ecdhCurve.split(':').every(curve => ecdhGroups.has(curve))) throw contextError('Failed to set ECDH curve');
    }
    if (isSet(clientCertEngine)) {
      if (typeof clientCertEngine !== 'string') throw wrongType('options.clientCertEngine', textOrNothing, clientCertEngine);
      throw wrongEngine();
    }
    if (options.dhparam === 'auto') throw codedError(Error, 'ERR_CRYPTO_UNSUPPORTED_OPERATION', 'Automatic DH parameter selection is not supported');
    for (const [version, which] of [[minVersion, 'minimum'], [maxVersion, 'maximum']]) {
      if (version != null && !(typeof version === 'string' && version in versions)) {
        throw codedError(TypeError, 'ERR_TLS_INVALID_PROTOCOL_VERSION', `${JSON.stringify(version)} is not a valid ${which} TLS protocol version`);
      }
    }
    if (isSet(ticketKeys)) {
      validateBuffer(ticketKeys, 'options.ticketKeys');
      if (ticketKeys.byteLength !== 48) throw wrongValue('options.ticketKeys', ticketKeys.byteLength, 'must be exactly 48 bytes');
    }
    if (isSet(sessionTimeout)) validateInteger(sessionTimeout, 'options.sessionTimeout', 0, 2147483647);
  }

  const isBytes = value => ArrayBuffer.isView(value) || value instanceof ArrayBuffer;
  /** Memory that another thread may change between the check and the use. */
  const isShared = value => value instanceof SharedArrayBuffer || (ArrayBuffer.isView(value) && value.buffer instanceof SharedArrayBuffer);
  const isPemObject = value => value !== null && typeof value === 'object' && !isBytes(value) && 'pem' in value;
  const isPemItem = value => typeof value === 'string' || isBytes(value) || (Array.isArray(value) && value.every(isPemObject)) || blobBytes(value) !== undefined;
  /** For key, cert, ca and crl. Bun takes a BunFile as well. */
  function validatePem(name, value) {
    if (isPemItem(value)) return;
    const wrong = Array.isArray(value) ? value.find(item => !isPemItem(item)) : value;
    if (Array.isArray(value) && value.every(isPemItem)) return;
    throw wrongType(name, 'of type string or an instance of Buffer, TypedArray, DataView, or BunFile', wrong);
  }

  /** `{ pem, passphrase }` entries of `key` become plain ones, in the clear. */
  function normalizeKey(key, passphrase) {
    if (!key || !(Array.isArray(key) ? key.some(isPemObject) : isPemObject(key))) return key;
    return (Array.isArray(key) ? key : [key]).map(entry => (isPemObject(entry) ? { pem: entry.pem, passphrase: entry.passphrase ?? passphrase } : entry));
  }

  const pfxErrors = {
    __proto__: null,
    Mac: 'PFX MAC verification failed - is the passphrase correct?',
    Key: 'Unable to load private key from PFX data',
    Certificate: 'Unable to load certificate from PFX data',
  };
  function parsePkcs12(pfx, passphrase) {
    // Also of a buffer that was given away nothing is left.
    const bytes = typeof pfx === 'string' ? Buffer.from(pfx, 'latin1') : !isBytes(pfx) ? blobBytes(pfx) : pfx.byteLength > 0 ? viewOf(pfx) : undefined;
    if (!bytes || bytes.length === 0) throw new Error('PFX certificate argument is mandatory');
    const parsed = JSON.parse(native.pkcs12(bytes, passphrase == null ? '' : String(passphrase)));
    if (parsed.error) {
      if (parsed.error === 'Parse') {
        const b = Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength);
        // Legacy OpenSSL PKCS#12 encryption OIDs (RC2-CBC 1.2.840.113549.3.2 or PKCS#12 RC2/RC4 PBE)
        if (b.includes(Buffer.from('06082a864886f70d0302', 'hex')) ||
            b.includes(Buffer.from('060a2a864886f70d010c0106', 'hex')) ||
            b.includes(Buffer.from('060a2a864886f70d010c0105', 'hex')) ||
            b.includes(Buffer.from('060a2a864886f70d010c0102', 'hex')) ||
            b.includes(Buffer.from('060a2a864886f70d010c0101', 'hex'))) {
          throw codedError(Error, 'ERR_CRYPTO_UNSUPPORTED_OPERATION', 'Unsupported PKCS12 PFX data');
        }
      }
      throw new Error(pfxErrors[parsed.error] ?? 'Unable to load PFX certificate');
    }
    return parsed;
  }
  const viewOf = value => (value instanceof ArrayBuffer ? new Uint8Array(value) : new Uint8Array(value.buffer, value.byteOffset, value.byteLength));
  const listOf = value => (value == null ? [] : Array.isArray(value) ? [...value] : [value]);

  /** Turns `pfx` into key, cert and `_pfxExtraCACerts`. */
  function processPfxOptions(options) {
    if (options == null || options.pfx == null) return options;
    const out = { ...options };
    const keys = listOf(out.key), certs = listOf(out.cert), authorities = [];
    const entries = Array.isArray(out.pfx) ? out.pfx : [out.pfx];
    // With several identities each needs its own chain.
    const several = entries.length + Math.max(keys.length, certs.length) > 1;
    for (const entry of entries) {
      const wrapped = entry !== null && typeof entry === 'object' && !isBytes(entry) && entry.buf !== undefined;
      const { key, cert, ca } = parsePkcs12(wrapped ? entry.buf : entry, (wrapped && entry.passphrase) || out.passphrase);
      keys.push(key);
      certs.push(several && ca ? cert + ca : cert);
      if (ca) authorities.push(ca);
    }
    out.key = keys.length === 1 ? keys[0] : keys;
    out.cert = certs.length === 1 ? certs[0] : certs;
    if (authorities.length) out._pfxExtraCACerts = authorities;
    out.pfx = undefined;
    return out;
  }

  /** The suites of TLS 1.3 are not chosen by `ciphers`; a list of nothing else means that version only. */
  const isTls13CipherEntry = entry => /^[!\-+]?TLS_/.test(entry);
  function stripTls13Ciphers(ciphers) {
    if (!ciphers.includes('TLS_')) return { ciphers, onlyTls13: false };
    const kept = ciphers.split(':').filter(name => name && !isTls13CipherEntry(name)).join(':');
    return { ciphers: kept, onlyTls13: kept === '' };
  }

  // Contexts

  const CIPHER_SERVER_PREFERENCE = 0x400000;
  let liveContexts = 0;
  const releaseContext = new FinalizationRegistry(id => {
    liveContexts--;
    native.contextRelease(id);
  });
  /** Contexts by what they were made from: a client that connects often makes one. */
  const interned = new Map();
  let idOf, policyOf;

  /** What the engine calls a context, behind the `context` of node:tls's. */
  const NativeSecureContext = class SecureContext {
    #id;
    #shared;
    #policy = {};
    static {
      idOf = context => (context !== null && typeof context === 'object' && #id in context ? context.#id : undefined);
      /** What it was made to ask of clients: { requestCert, rejectUnauthorized }. */
      policyOf = context => context.#policy;
    }
    constructor(id, shared) {
      if (typeof id !== 'number') throw new TypeError('Illegal constructor');
      this.#id = id;
      this.#shared = shared;
      liveContexts++;
      releaseContext.register(this, id);
    }
    static make(options, shared) {
      const json = JSON.stringify(options);
      const known = shared ? interned.get(json)?.deref() : undefined;
      if (known) return known;
      const id = native.context(json);
      if (typeof id !== 'number') throw contextError(id ?? 'Failed to create SSL context');
      const context = new NativeSecureContext(id, shared);
      context.#policy = { requestCert: options.request_cert, rejectUnauthorized: options.reject_unauthorized };
      if (shared) {
        // The keys of the map hold private keys: keep few.
        for (const [key, ref] of interned) if (interned.size >= 32 || !ref.deref()) interned.delete(key);
        interned.set(json, new WeakRef(context));
      }
      return context;
    }
    /** The one that all share who ask for the same. */
    static intern(options) { return readTlsOptions(options ?? {}, false).context; }
    addCACert(pem) {
      if (this.#shared) throw new Error('cannot mutate a shared SecureContext; use tls.createSecureContext()');
      const [text] = pem === undefined ? [] : pemList(pem);
      if (text === undefined) throw invalidArgument('addCACert requires a certificate');
      const failed = native.contextAddCa(this.#id, text);
      if (failed !== undefined) throw new Error('Invalid CA certificate');
    }
  };
  const contextWith = (id, shared) => new NativeSecureContext(id, shared);

  function pemText(value) {
    if (typeof value === 'string') return value;
    const bytes = isBytes(value) ? viewOf(value) : blobBytes(value);
    return Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength).toString('latin1');
  }
  /** A flat list of the texts in key, cert, ca or crl, which may be a list of lists. */
  function pemList(value) {
    if (!value) return [];
    if (Array.isArray(value)) return value.flatMap(pemList);
    return [pemText(isPemObject(value) ? value.pem : value)];
  }

  function keyList(key, passphrase) {
    const secret = passphrase == null ? null : String(passphrase);
    return listOf(key).flat().filter(Boolean).map(entry => (isPemObject(entry)
      ? { pem: pemText(entry.pem), passphrase: entry.passphrase ?? secret }
      : { pem: pemText(entry), passphrase: secret }));
  }

  /** What tls.DEFAULT_CIPHERS was set to. */
  let assignedCiphers;
  /** `options` as createSecureContext takes them, checked, but with versions as numbers. */
  function nativeContext(options, shared) {
    const { sessionTimeout, secureOptions, ecdhCurve, ca, maxVersion, sigalgs, rejectUnauthorized } = options;
    let { ciphers, minVersion } = options;
    if (!ciphers && assignedCiphers) {
      ciphers = assignedCiphers.ciphers;
      if (assignedCiphers.onlyTls13) minVersion = versions['TLSv1.3'];
    }
    return NativeSecureContext.make({
      key: keyList(options.key, options.passphrase),
      cert: pemList(options.cert),
      // Without a certificate in it nobody is trusted, but another kind of PEM is no error.
      ca: ca ? pemList(ca).filter(text => !/-----BEGIN /.test(text) || /-----BEGIN (?:TRUSTED |X509 )?CERTIFICATE-----/.test(text)) : null,
      crl: pemList(options.crl),
      ciphers: ciphers || null,
      sigalgs: sigalgs ?? null,
      groups: ecdhCurve && ecdhCurve !== 'auto' ? ecdhCurve : null,
      min_version: minVersion || 0,
      max_version: maxVersion || 0,
      secure_options: secureOptions ? Number(BigInt.asUintN(32, BigInt(Math.trunc(secureOptions)))) : 0,
      session_timeout: sessionTimeout || 0,
      allow_partial_trust_chain: Boolean(options.allowPartialTrustChain),
      request_cert: options.requestCert === true,
      reject_unauthorized: rejectUnauthorized === undefined || Boolean(rejectUnauthorized),
      ...(options.ticketKeys ? { ticket_key: Buffer.from(viewOf(options.ticketKeys)).toString('hex') } : {}),
    }, shared);
  }

  let defaultCurve = 'auto', defaultMinVersion = 'TLSv1.2', defaultMaxVersion = 'TLSv1.3';
  {
    const { execArgv = [] } = process;
    const last = (...flags) => flags.find(flag => execArgv.includes(flag));
    defaultMinVersion = { '--tls-min-v1.0': 'TLSv1', '--tls-min-v1.1': 'TLSv1.1', '--tls-min-v1.3': 'TLSv1.3' }[last('--tls-min-v1.0', '--tls-min-v1.1', '--tls-min-v1.2', '--tls-min-v1.3')] ?? defaultMinVersion;
    if (last('--tls-max-v1.3', '--tls-max-v1.2') === '--tls-max-v1.2') defaultMaxVersion = 'TLSv1.2';
  }

  /** The certificates that setDefaultCACertificates() put in the place of the others. */
  let defaultAuthorities;

  const untilNul = name => (typeof name === 'string' && name.includes('\0') ? name.slice(0, name.indexOf('\0')) : name);

  function contextFor(options, shared) {
    options = processPfxOptions(options ?? {});
    const { _pfxExtraCACerts: authorities, secureProtocol, honorCipherOrder } = options;
    const version = protocolVersion(secureProtocol);
    const context = nativeContext({
      ...options,
      key: normalizeKey(options.key, options.passphrase),
      ecdhCurve: options.ecdhCurve === undefined ? defaultCurve : options.ecdhCurve,
      secureOptions: honorCipherOrder ? options.secureOptions | 0 | CIPHER_SERVER_PREFERENCE : options.secureOptions,
      minVersion: version ?? versionNumber(options.minVersion ?? defaultMinVersion),
      maxVersion: version ?? versionNumber(options.maxVersion ?? defaultMaxVersion),
    }, shared && !authorities);
    for (const pem of authorities ?? []) context.addCACert(pem);
    return context;
  }

  const InternalSecureContext = class SecureContext {
    context;
    servername;
    constructor(options, shared = false) {
      if (defaultAuthorities !== undefined && (options == null || (options.ca == null && options.caFile == null))) options = { ...options, ca: defaultAuthorities };
      if (options) {
        validateSecureContextOptions(options);
        options = readFileOptions(options);
        for (const name of ['cert', 'key', 'ca', 'crl']) if (options[name]) validatePem(`options.${name}`, options[name]);
        // Only a server takes an empty list of revocations for none.
        const { crl } = options;
        if (crl === false || crl === 0) throw codedError(TypeError, 'ERR_INVALID_ARG_TYPE', 'TLSOptions.crl must be of type string, ArrayBuffer, Blob, array of <string, ArrayBuffer, or Blob>, or null');
        if (crl === '' || (Array.isArray(crl) && crl.includes(''))) throw codedError(Error, 'ERR_CRYPTO_OPERATION_FAILED', 'Failed to parse CRL');
        if (options.servername != null && typeof options.servername !== 'string') throw new TypeError('servername argument must be an string');
        if (options.secureOptions != null && typeof options.secureOptions !== 'number') throw new TypeError('secureOptions argument must be an number');
        if (options.ciphers?.includes('TLS_')) {
          const { ciphers, onlyTls13 } = stripTls13Ciphers(options.ciphers);
          options = { ...options, ciphers };
          if (onlyTls13) options.minVersion = 'TLSv1.3';
        }
      }
      this.context = contextFor(options, shared);
      this.servername = options?.servername;
    }
  };
  function SecureContext(options) { return createSecureContext(options); }
  SecureContext.prototype = InternalSecureContext.prototype;
  InternalSecureContext.prototype.constructor = SecureContext;

  function createSecureContext(options) {
    return options instanceof InternalSecureContext ? options : new InternalSecureContext(options);
  }

  /** The context for `name`: labels from the left, an exact one before `*`, which stands for one label. */
  function selectServerName(contexts, name) {
    if (!name || name.includes('\0')) return undefined;
    const labels = name.toLowerCase().replace(/\.$/, '').split('.');
    // The last registration of a name is the one that counts.
    let found = [...contexts].map(([pattern, context]) => ({ labels: String(pattern).toLowerCase().split('.'), context })).filter(entry => entry.labels.length === labels.length).reverse();
    const search = (entries, at) => {
      if (entries.length === 0 || at === labels.length) return entries[0]?.context;
      return search(entries.filter(entry => entry.labels[at] === labels[at]), at + 1) ?? search(entries.filter(entry => entry.labels[at] === '*' && labels[at] !== '*'), at + 1);
    };
    return search(found, 0);
  }

  // Certificates

  const fromDer = der => Buffer.from(der.buffer, der.byteOffset, der.byteLength);
  const linesOf = (der, width) => fromDer(der).toString('base64').match(new RegExp(`.{1,${width}}`, 'g')).join('\n');
  /** As OpenSSL writes it. */
  const toPem = der => `-----BEGIN CERTIFICATE-----\n${linesOf(der, 64)}\n-----END CERTIFICATE-----\n`;
  /** As the list of Mozilla's roots has it, in Node and in Bun. */
  const toRootPem = der => `-----BEGIN CERTIFICATE-----\n${linesOf(der, 72)}\n-----END CERTIFICATE-----`;
  const grouped = (pairs, target, single) => {
    for (const [key, value] of pairs) {
      if (!Object.hasOwn(target, key)) target[key] = single ? value : [value];
      else if (Array.isArray(target[key])) target[key].push(value);
      else target[key] = [target[key], value];
    }
    return target;
  };

  /** What a certificate says, to be handed out by `legacyCertificate`. */
  function readCertificate(der) {
    const text = native.certificate(der);
    if (typeof text !== 'string') return undefined;
    const said = JSON.parse(text);
    const names = (pairs, single) => {
      if (pairs.length === 0) return undefined;
      const all = grouped(pairs, Object.create(null), single);
      const lists = Object.keys(all).filter(name => Array.isArray(all[name]));
      return { all, lists, hasLists: lists.length > 0 };
    };
    return { der, key: native.certificateKey(der), said, subject: names(said.subject, true), issuer: names(said.issuer, true), infoAccess: names(said.infoAccess, false) };
  }
  const setProto = Object.setPrototypeOf;
  const bufProto = Buffer.prototype;
  const copyBytes = bytes => setProto(bytes.slice(), bufProto);
  function copyNames(names) {
    if (names === undefined) return undefined;
    const copy = { __proto__: null, ...names.all };
    if (names.hasLists) {
      const lists = names.lists;
      for (let i = 0; i < lists.length; i++) {
        const name = lists[i];
        copy[name] = copy[name].slice();
      }
    }
    return copy;
  }

  /** A certificate that was read, as getPeerCertificate() gives it: new each time, for whoever asks may change it. */
  function legacyCertificate(read) {
    if (read === undefined) return undefined;
    const said = read.said;
    const rSub = read.subject;
    const subject = rSub !== undefined ? (rSub.hasLists ? copyNames(rSub) : { __proto__: null, ...rSub.all }) : undefined;
    const rIss = read.issuer;
    const issuer = rIss !== undefined ? (rIss.hasLists ? copyNames(rIss) : { __proto__: null, ...rIss.all }) : undefined;
    const subjectaltname = said.subjectaltname ?? undefined;
    const rIa = read.infoAccess;
    const infoAccess = rIa !== undefined ? (rIa.hasLists ? copyNames(rIa) : { __proto__: null, ...rIa.all }) : undefined;
    const ext_key_usage = said.ext_key_usage != null ? said.ext_key_usage.slice() : undefined;
    const raw = copyBytes(read.der);
    if (said.modulus !== null) {
      return {
        subject,
        issuer,
        subjectaltname,
        infoAccess,
        modulus: said.modulus,
        exponent: said.exponent,
        bits: said.bits,
        pubkey: copyBytes(read.key),
        valid_from: said.valid_from,
        valid_to: said.valid_to,
        fingerprint: said.fingerprint,
        fingerprint256: said.fingerprint256,
        fingerprint512: said.fingerprint512,
        ext_key_usage,
        serialNumber: said.serialNumber,
        raw,
        ca: said.ca,
      };
    }
    if (said.asn1Curve !== null) {
      return {
        subject,
        issuer,
        subjectaltname,
        infoAccess,
        bits: said.bits,
        pubkey: copyBytes(read.key),
        asn1Curve: said.asn1Curve,
        nistCurve: said.nistCurve,
        valid_from: said.valid_from,
        valid_to: said.valid_to,
        fingerprint: said.fingerprint,
        fingerprint256: said.fingerprint256,
        fingerprint512: said.fingerprint512,
        ext_key_usage,
        serialNumber: said.serialNumber,
        raw,
        ca: said.ca,
      };
    }
    return {
      subject,
      issuer,
      subjectaltname,
      infoAccess,
      valid_from: said.valid_from,
      valid_to: said.valid_to,
      fingerprint: said.fingerprint,
      fingerprint256: said.fingerprint256,
      fingerprint512: said.fingerprint512,
      ext_key_usage,
      serialNumber: said.serialNumber,
      raw,
      ca: said.ca,
    };
  }

  const unfqdn = name => name.replace(/[.]$/, '');
  const hostLabels = name => unfqdn(name).replace(/[A-Z]/g, letter => letter.toLowerCase()).split('.');

  function matchesPattern(labels, pattern) {
    if (!pattern) return false;
    const wanted = hostLabels(pattern);
    if (labels.length !== wanted.length || wanted.includes('') || wanted.some(label => /[^\u0021-\u007F]/u.test(label))) return false;
    for (let i = labels.length - 1; i > 0; i--) if (labels[i] !== wanted[i]) return false;
    const [first] = labels, parts = wanted[0].split('*');
    if (parts.length === 1 || wanted[0].includes('xn--')) return first === wanted[0];
    // One star, over at least two more labels.
    if (parts.length > 2 || wanted.length <= 2) return false;
    const [prefix, suffix] = parts;
    return first !== '' && prefix.length + suffix.length <= first.length && first.startsWith(prefix) && first.endsWith(suffix);
  }

  const jsonString = /^"(?:[^"\\\u0000-\u001f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*"/;
  /** Names with commas and the like are quoted, so that one cannot pass for several (CVE-2021-44532). */
  function splitAltNames(altNames) {
    if (!altNames.includes('"')) return altNames.split(', ');
    const result = [];
    let token = '', offset = 0;
    while (offset !== altNames.length) {
      const comma = altNames.indexOf(', ', offset), quote = altNames.indexOf('"', offset);
      if (quote !== -1 && (comma === -1 || quote < comma)) {
        token += altNames.slice(offset, quote);
        const match = jsonString.exec(altNames.slice(quote));
        if (!match) throw codedError(SyntaxError, 'ERR_TLS_CERT_ALTNAME_FORMAT', 'Invalid subject alternative name string');
        token += JSON.parse(match[0]);
        offset = quote + match[0].length;
      } else if (comma !== -1) {
        result.push(token + altNames.slice(offset, comma));
        token = '';
        offset = comma + 2;
      } else {
        token += altNames.slice(offset);
        offset = altNames.length;
      }
    }
    result.push(token);
    return result;
  }

  /** One spelling for each address; undefined for what is none. */
  function canonicalAddress(text) {
    const family = isIP(text);
    if (family === 4) return text;
    if (family !== 6) return undefined;
    const { hostname } = new URL(`http://[${text.replace(/%.*$/, '')}]`);
    return hostname.slice(1, -1);
  }

  function checkServerIdentity(hostname, cert) {
    const { subject, subjectaltname: altNames } = cert;
    const names = [], addresses = [];
    hostname = `${hostname}`;
    const ascii = unfqdn(/[^\u0000-\u007F]/.test(hostname) ? idnaToASCII(hostname) : hostname);
    hostname = unfqdn(hostname);
    if (altNames) for (const name of splitAltNames(altNames)) {
      if (name.startsWith('DNS:')) names.push(name.slice(4));
      else if (name.startsWith('IP Address:')) addresses.push(canonicalAddress(name.slice(11)));
    }
    let valid = false, reason = 'Unknown reason';
    if (isIP(hostname)) {
      const address = canonicalAddress(hostname);
      valid = address !== undefined && addresses.includes(address);
      if (!valid) reason = `IP: ${hostname} is not in the cert's list: ${addresses.join(', ')}`;
    } else if (names.length > 0 || subject?.CN) {
      const labels = /[^A-Za-z0-9._-]/.test(ascii) ? [] : hostLabels(ascii);
      if (names.length > 0) {
        valid = names.some(name => matchesPattern(labels, name));
        if (!valid) reason = `Host: ${hostname}. is not in the cert's altnames: ${altNames}`;
      } else {
        const { CN } = subject;
        valid = listOf(CN).some(name => matchesPattern(labels, name));
        if (!valid) reason = `Host: ${hostname}. is not cert's CN: ${CN}`;
      }
    } else reason = 'Cert does not contain a DNS name';
    if (valid) return undefined;
    const error = codedError(Error, 'ERR_TLS_CERT_ALTNAME_INVALID', `Hostname/IP does not match certificate's altnames: ${reason}`);
    return Object.assign(error, { reason, host: hostname, cert });
  }

  /** The certificates that the runtime trusts, in PEM. */
  let bundledRoots, systemRoots, extraRoots, defaultRoots;
  const bundledCertificates = () => (bundledRoots ??= Object.freeze(native.roots().map(toRootPem)));
  const systemCertificates = () => (systemRoots ??= Object.freeze(native.systemCertificates().map(toPem)));
  function extraCertificates() {
    const { NODE_EXTRA_CA_CERTS: path } = process.env;
    return (extraRoots ??= Object.freeze(path ? native.certificates(path).map(toPem) : []));
  }
  function defaultCertificates() {
    if (defaultRoots) return defaultRoots;
    const { execArgv = [], env } = process;
    const list = [...bundledCertificates()];
    if (execArgv.includes('--use-system-ca') || env.NODE_USE_SYSTEM_CA === '1') list.push(...systemCertificates());
    if (env.NODE_EXTRA_CA_CERTS) list.push(...extraCertificates());
    return (defaultRoots = Object.freeze(list));
  }

  function encodeProtocols(protocols) {
    const parts = protocols.map((protocol, i) => {
      const bytes = Buffer.from(String(protocol));
      if (bytes.length > 255) {
        const error = new RangeError(`The byte length of the protocol at index ${i} exceeds the maximum length. It must be <= 255. Received ${bytes.length}`);
        throw Object.assign(error, { code: 'ERR_OUT_OF_RANGE' });
      }
      return Buffer.concat([Buffer.from([bytes.length]), bytes]);
    });
    return Buffer.concat(parts);
  }
  function decodeProtocols(wire) {
    const protocols = [];
    for (let i = 0; i < wire.length; i += 1 + wire[i]) protocols.push(wire.toString('latin1', i + 1, i + 1 + wire[i]));
    return protocols;
  }
  function convertALPNProtocols(protocols, out) {
    if (Array.isArray(protocols)) out.ALPNProtocols = encodeProtocols(protocols);
    else if (ArrayBuffer.isView(protocols)) out.ALPNProtocols = Buffer.from(viewOf(protocols));
  }

  /**
   * What the Zig host parses, of the `tls` of `Bun.serve`: options, or a list of them of which all but the first have
   * the `serverName` they are for. The contexts live as long as the result is kept.
   */
  function serveOptions(tls) {
    const [first, ...others] = listOf(tls).map(options => readTlsOptions(options, true));
    const named = [...(first.servername ? [first] : []), ...others];
    const policy = ({ context, requestCert, rejectUnauthorized, alpn }) => ({
      context: idOf(context), request_cert: requestCert, require_cert: requestCert && rejectUnauthorized, alpn: [...(alpn ?? [])],
    });
    return {
      contexts: [first, ...others].map(options => options.context),
      text: JSON.stringify({
        ...policy(first),
        names: named.map(options => ({ name: options.servername, ...policy(options) })),
      }),
    };
  }

  const verifiesByDefault = () => process.env.NODE_TLS_REJECT_UNAUTHORIZED !== '0';

  /** `options` with what Bun, unlike Node, also reads from files. */
  function readFileOptions(options) {
    const read = {};
    for (const name of ['key', 'cert', 'ca']) {
      const text = options[name] ? undefined : readFileOption(options, `${name}File`);
      if (text) read[name] = text;
    }
    readFileOption(options, 'dhParamsFile');
    return Object.keys(read).length > 0 ? { ...options, ...read } : options;
  }
  function readFileOption(tls, field) {
    const path = tls[field];
    if (path == null) return undefined;
    if (typeof path !== 'string') throw invalidArgument(`TLSOptions.${field} must be a string`);
    if (path.includes('\0')) throw codedError(TypeError, 'ERR_INVALID_ARG_VALUE', `TLSOptions.${field} must be a path without null bytes`);
    try { return fs.readFileSync(path); } catch { throw invalidArgument(`Unable to access ${field} path`); }
  }

  const typeCheck = (tls, type, ...names) => {
    for (const name of names) {
      const value = tls[name];
      if (isSet(value) && typeof value !== type) throw invalidArgument(`TLSOptions.${name === 'servername' ? 'serverName' : name} must be a ${type}`);
    }
  };

  const nativeOptions = [
    'secureContext', 'passphrase', 'dhParamsFile', 'serverName', 'servername', 'lowMemoryMode', 'rejectUnauthorized', 'requestCert', 'ca', 'cert', 'key', 'crl', 'pfx',
    'secureOptions', 'keyFile', 'certFile', 'caFile', 'ALPNProtocols', 'ciphers', 'sigalgs', 'ecdhCurve', 'minVersion', 'maxVersion', 'sessionTimeout', 'allowPartialTrustChain', 'identity',
  ];
  /** Every option once, and none from Object.prototype, where whoever pollutes it would decide on the trust. */
  function pickOptions(tls) {
    const picked = { __proto__: null };
    for (const name of nativeOptions) {
      let holder = tls;
      while (holder !== null && holder !== Object.prototype && !Object.hasOwn(holder, name)) holder = Object.getPrototypeOf(holder);
      if (holder === null || holder === Object.prototype) continue;
      const value = tls[name];
      if (value !== undefined) picked[name] = value;
    }
    return picked;
  }

  /** The native context that Bun's sockets are given with their options, if any. */
  function givenContext(value) {
    if (!value) return undefined;
    if (idOf(value) === undefined) throw wrongType('secureContext', 'SecureContext', value);
    return value;
  }

  const files = 'string, ArrayBuffer, Blob, array of <string, ArrayBuffer, or Blob>, or null';
  /** key, cert, ca or crl, or undefined for none. */
  function readPem(tls, name) {
    const value = tls[name];
    if (value == null || (Array.isArray(value) && value.length === 0 && value !== Array.prototype)) return undefined;
    const fits = item => !isShared(item) && (isPemObject(item) || (!Array.isArray(item) && isPemItem(item)));
    if (Array.isArray(value) && value !== Array.prototype) {
      if (!value.every(fits)) throw invalidArgument(`element of TLSOptions.${name} must be of type string, ArrayBuffer, or Blob`);
    } else if (!fits(value)) throw invalidArgument(`TLSOptions.${name} must be of type ${files}`);
    for (const item of listOf(value)) {
      if (!isBytes(item) && typeof item !== 'string' && blobBytes(item)?.length === 0) throw invalidArgument(`TLSOptions.${name} is an empty file`);
    }
    // An empty text is one without PEM, and not none.
    return Array.isArray(value) ? value.map(item => item || '\n') : value || '\n';
  }

  /**
   * `options.tls` as Bun's native interfaces take it. `strict` for a socket of Bun, whose context is a native one: what
   * that asks of clients holds whatever is written next to it, as they are checked against its store.
   */
  function readTlsOptions(tls, isServer, secureContext, strict) {
    if (tls === true) tls = {};
    if (tls === null || typeof tls !== 'object' || Array.isArray(tls)) throw invalidArgument('TLSOptions must be an object');
    tls = pickOptions(tls);
    if (secureContext) tls.secureContext = secureContext;
    typeCheck(tls, 'boolean', 'rejectUnauthorized', 'requestCert', 'lowMemoryMode', 'allowPartialTrustChain');
    typeCheck(tls, 'string', 'passphrase', 'serverName', 'servername', 'ciphers', 'sigalgs', 'ecdhCurve');
    typeCheck(tls, 'number', 'secureOptions', 'sessionTimeout');
    tls = Object.setPrototypeOf(processPfxOptions(tls), null);
    const servername = tls.serverName ?? tls.servername;
    if (servername?.includes('\0')) throw invalidArgument('"serverName" must not contain null bytes');
    const own = { secureContext: strict ? givenContext(tls.secureContext) : tls.secureContext?.context ?? tls.secureContext };
    let { requestCert = false, rejectUnauthorized } = tls;
    if (idOf(own.secureContext) !== undefined) {
      if (isServer) {
        const policy = policyOf(own.secureContext);
        if (requestCert && !policy.requestCert && strict === 'listen') throw codedError(TypeError, 'ERR_INVALID_ARG_VALUE', 'TLSOptions.requestCert needs a secureContext that was created with requestCert');
        if (policy.requestCert) {
          requestCert = true;
          rejectUnauthorized = policy.rejectUnauthorized || rejectUnauthorized === true;
        }
      }
    } else {
      const files = { __proto__: null };
      for (const name of ['ca', 'cert', 'key', 'crl']) files[name] = readPem(tls, name);
      for (const name of ['key', 'cert', 'ca']) files[name] ??= readFileOption(tls, `${name}File`);
      // Of use only for key exchanges that BoringSSL does not have either.
      readFileOption(tls, 'dhParamsFile');
      if (tls._pfxExtraCACerts) files.ca = [...listOf(files.ca), ...tls._pfxExtraCACerts];
      const range = value => (typeof value === 'string' ? versionNumber(value) : value) || 0;
      // Names of versions come from the rest of the runtime.
      for (const name of ['minVersion', 'maxVersion']) if (isSet(tls[name]) && !(typeof tls[name] === 'number' || tls[name] in versions)) throw invalidArgument(`TLSOptions.${name} must be a number`);
      const { ciphers, onlyTls13 } = stripTls13Ciphers(tls.ciphers ?? '');
      own.secureContext = nativeContext({
        __proto__: null, ...tls, ...files, ciphers,
        ca: files.ca ?? defaultAuthorities,
        minVersion: range(tls.minVersion) || (onlyTls13 ? versions['TLSv1.3'] : 0),
        maxVersion: range(tls.maxVersion),
      }, true);
    }
    const { ALPNProtocols } = tls;
    let alpn;
    if (typeof ALPNProtocols === 'string') alpn = Buffer.from(ALPNProtocols, 'latin1');
    else if (isBytes(ALPNProtocols) && !isShared(ALPNProtocols)) alpn = viewOf(ALPNProtocols);
    else if (isSet(ALPNProtocols)) throw invalidArgument('TLSOptions.ALPNProtocols must be of type string, ArrayBuffer, or null');
    // BoringSSL takes no part of a list that is not one.
    if (alpn?.length === 0 || (alpn && !isWireProtocols(alpn))) alpn = undefined;
    return {
      isServer, context: own.secureContext, alpn, servername,
      requestCert,
      rejectUnauthorized: rejectUnauthorized ?? (isServer || verifiesByDefault()),
      identity: tls.identity,
    };
  }
  function isWireProtocols(bytes) {
    let i = 0;
    while (i < bytes.length && bytes[i] > 0) i += 1 + bytes[i];
    return i === bytes.length;
  }

  let keylogPath, warnedOfKeylog = false;
  (process.execArgv ?? []).forEach((arg, i, args) => {
    if (arg.startsWith('--tls-keylog=')) keylogPath = arg.slice('--tls-keylog='.length);
    else if (arg === '--tls-keylog' && i + 1 < args.length) keylogPath = args[i + 1];
  });
  function appendKeylog(line) {
    if (!warnedOfKeylog) {
      warnedOfKeylog = true;
      process.emitWarning(`Using --tls-keylog makes TLS connections insecure by writing secret key material to file ${keylogPath}`);
    }
    try { fs.appendFileSync(keylogPath, line, { mode: 0o600 }); } catch {}
  }

  let warnedOfUnauthorized = false;
  /** As `rejectUnauthorized` is without one of its own. */
  function rejectsByDefault() {
    if (verifiesByDefault()) return true;
    if (!warnedOfUnauthorized) {
      warnedOfUnauthorized = true;
      process.emitWarning("Setting the NODE_TLS_REJECT_UNAUTHORIZED environment variable to '0' makes TLS connections and HTTPS requests insecure by disabling certificate verification.");
    }
    return false;
  }

  const supportedCiphers = [
    'DES-CBC3-SHA', 'AES128-SHA', 'AES256-SHA', 'PSK-AES128-CBC-SHA', 'PSK-AES256-CBC-SHA', 'AES128-GCM-SHA256', 'AES256-GCM-SHA384',
    'ECDHE-ECDSA-AES128-SHA', 'ECDHE-ECDSA-AES256-SHA', 'ECDHE-RSA-AES128-SHA', 'ECDHE-RSA-AES256-SHA', 'ECDHE-ECDSA-AES128-SHA256',
    'ECDHE-RSA-AES128-SHA256', 'ECDHE-ECDSA-AES128-GCM-SHA256', 'ECDHE-ECDSA-AES256-GCM-SHA384', 'ECDHE-RSA-AES128-GCM-SHA256',
    'ECDHE-RSA-AES256-GCM-SHA384', 'ECDHE-PSK-AES128-CBC-SHA', 'ECDHE-PSK-AES256-CBC-SHA', 'ECDHE-RSA-CHACHA20-POLY1305',
    'ECDHE-ECDSA-CHACHA20-POLY1305', 'ECDHE-PSK-CHACHA20-POLY1305',
  ];
  const tls13Ciphers = ['TLS_AES_128_GCM_SHA256', 'TLS_AES_256_GCM_SHA384', 'TLS_CHACHA20_POLY1305_SHA256'];
  const cipherNames = new Set([
    ...supportedCiphers,
    'DEFAULT', 'ALL', 'COMPLEMENTOFDEFAULT', 'COMPLEMENTOFALL', 'HIGH', 'MEDIUM', 'LOW', 'PSK', 'aNULL', 'eNULL', 'NULL', 'EXPORT', 'EXP',
    'kRSA', 'aRSA', 'RSA', 'kDHE', 'kEDH', 'DH', 'DHE', 'EDH', 'kECDHE', 'kEECDH', 'ECDHE', 'EECDH', 'ECDH', 'aECDSA', 'ECDSA', 'aDSS', 'DSS',
    'kPSK', 'aPSK', 'AES', 'AES128', 'AES256', 'AESGCM', 'AESCCM', 'CHACHA20', '3DES', 'DES', 'RC4', 'RC2', 'MD5', 'SHA', 'SHA1', 'SHA256',
    'SHA384', 'CAMELLIA', 'ARIA', 'SRP', 'TLSv1', 'TLSv1.0', 'TLSv1.2', 'TLSv1.3', 'SSLv3', 'FIPS',
  ]);
  /** A list that names nothing we know is refused before anything is connected. */
  function validateCiphers(ciphers, name = 'options') {
    if (!isSet(ciphers)) return;
    validateString(ciphers, `${name}.ciphers`);
    const legacy = ciphers.split(':').filter(entry => entry && !isTls13CipherEntry(entry));
    if (legacy.some(entry => entry.includes('@SECLEVEL'))) throw opensslError('error:0f000076:SSL routines:OPENSSL_internal:INVALID_COMMAND', 'ERR_SSL_INVALID_COMMAND');
    const known = entry => /^[!\-+@]|\+/.test(entry) || cipherNames.has(entry);
    const all = ciphers.split(':').filter(Boolean);
    if (legacy.length > 0 ? !legacy.some(known) : all.length > 0 && !all.some(entry => tls13Ciphers.includes(entry.replace(/^[!\-+]/, '')))) {
      throw Object.assign(codedError(Error, 'ERR_SSL_NO_CIPHER_MATCH', 'No cipher match'), { reason: 'no cipher match', library: 'SSL routines' });
    }
  }
  let defaultCiphers = 'ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES128-SHA256:ECDHE-RSA-AES256-SHA384:HIGH:!aNULL:!eNULL:!EXPORT:!DES:!RC4:!MD5:!PSK:!SRP:!CAMELLIA';
  const allDefaultCiphers = () => `TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256:TLS_AES_128_GCM_SHA256${defaultCiphers ? `:${defaultCiphers}` : ''}`;

  function readServerCallbacks(self, options) {
    const { SNICallback, ALPNCallback } = options;
    if (SNICallback != null) {
      validateFunction(SNICallback, 'options.SNICallback');
      self._SNICallback = SNICallback;
    }
    if (ALPNCallback != null) {
      validateFunction(ALPNCallback, 'options.ALPNCallback');
      if (options.ALPNProtocols !== undefined) throw codedError(TypeError, 'ERR_TLS_ALPN_CALLBACK_WITH_PROTOCOLS', 'The ALPNCallback and ALPNProtocols TLS options are mutually exclusive');
      self._ALPNCallback = ALPNCallback;
    }
  }

  const serverContextOptions = [
    'key', 'cert', 'ca', 'crl', 'allowPartialTrustChain', 'sessionTimeout', 'sigalgs', 'ecdhCurve', 'passphrase', 'servername', 'secureOptions',
    'ciphers', 'secureProtocol', 'minVersion', 'maxVersion',
  ];

  function getCiphers() {
    return [...tls13Ciphers, ...supportedCiphers].map(name => name.toLowerCase()).sort();
  }

  function setDefaultCACertificates(certs) {
    if (!Array.isArray(certs)) throw invalidArgument(`The "certs" argument must be an instance of Array. Received ${describe(certs)}`);
    const list = certs.map((cert, i) => {
      if (typeof cert !== 'string' && !ArrayBuffer.isView(cert)) throw invalidArgument(`The "certs[${i}]" argument must be of type string or an instance of ArrayBufferView. Received ${describe(cert)}`);
      return pemText(cert);
    });
    const blocks = new Set();
    for (const text of list) for (const [block] of text.matchAll(/-----BEGIN (?:X509 |TRUSTED )?CERTIFICATE-----[\s\S]*?-----END (?:X509 |TRUSTED )?CERTIFICATE-----/g)) {
      const der = Buffer.from(block.replace(/-----[^-]+-----|\s/g, ''), 'base64');
      if (typeof native.certificate(der) === 'string') blocks.add(toPem(der));
    }
    if (blocks.size === 0 && list.length > 0) throw codedError(Error, 'ERR_CRYPTO_OPERATION_FAILED', 'No valid certificates found in the provided array');
    defaultAuthorities = [...blocks];
  }

  function getCACertificates(type = 'default') {
    validateString(type, 'type');
    switch (type) {
      case 'default': return defaultAuthorities?.slice() ?? defaultCertificates();
      case 'bundled': return bundledCertificates();
      case 'system': return systemCertificates();
      case 'extra': return extraCertificates();
    }
    throw wrongValue('type', type);
  }

  // Connections

  const OUTPUT = 1, PLAIN = 2, CONNECTED = 4, WAIT_SNI = 8, WAIT_ALPN = 16, WAIT_VERIFY = 32, FAILED = 64, READ_CLOSED = 128, KEYLOG = 512, REJECTED = 1024;
  /** Above these bits is the number of sessions that the peer gave. */
  const SESSIONS = 11;
  /** How much is encrypted at once. */
  const batch = 65536;
  const noBytes = new Uint8Array(0);
  const releaseSession = new FinalizationRegistry(id => native.release(id));
  const kConnection = Symbol('home.tls.connection');
  const kContext = Symbol('home.tls.context');
  const kContexts = Symbol('home.tls.contexts');
  const kOptions = Symbol('home.tls.options');
  const kKeylog = Symbol('home.tls.keylog');
  const kReported = Symbol('home.tls.reported');
  const kDeliver = Symbol('home.tls.deliver');
  const kAttach = Symbol('home.tls.attach');
  /** An option of the runtime's own: `new TLSSocket(stream, { [kServer]: server })` is one that the server accepted. */
  const kServer = Symbol('home.tls.server');
  const kAdopted = Symbol('home.tls.adopted');
  const kConnectOptions = Symbol.for('::buntlsconnectoptions::');
  function onCarrierData(chunk) { const c = this._tlsConn; if (c) c.feed(typeof chunk === 'string' ? Buffer.from(chunk) : chunk); }
  function onCarrierDrain() { const c = this._tlsConn; if (c) { c.congested = false; c.socket._flushWrites(); } }
  function onCarrierEnd() { const c = this._tlsConn; if (c) c.onCarrierEnd(); }
  function onCarrierError(error) { const c = this._tlsConn; if (c) c.onCarrierError(error); }
  function onCarrierClose() { const c = this._tlsConn; if (c) c.onCarrierClose(); }
  function forwardLookup(...args) { this._tlsSocket?.emit('lookup', ...args); }
  function forwardAttempt(...args) { this._tlsSocket?.emit('connectionAttempt', ...args); }
  function forwardAttemptFailed(...args) { this._tlsSocket?.emit('connectionAttemptFailed', ...args); }
  function forwardAttemptTimeout(...args) { this._tlsSocket?.emit('connectionAttemptTimeout', ...args); }
  const passedOnFns = [
    ['lookup', forwardLookup],
    ['connectionAttempt', forwardAttempt],
    ['connectionAttemptFailed', forwardAttemptFailed],
    ['connectionAttemptTimeout', forwardAttemptTimeout],
  ];

  const isStream = value => value !== null && typeof value === 'object' && typeof value.on === 'function' && typeof value.write === 'function';
  const sessionBytes = session => (session == null ? noBytes : typeof session === 'string' ? Buffer.from(session, 'latin1') : viewOf(session));
  const verifyFailure = ({ code, reason }) => Object.assign(new Error(reason), { code });
  /** A protocol's name, whose bytes the engine gives as text if they are UTF-8, and else as numbers. */
  const protocolName = name => (name ? Buffer.from(name).toString('latin1') : false);

  /** The engine of one side, between `socket`, the TLSSocket that is used, and `carrier`, the stream that its bytes go over. */
  class Connection {

    /** Reads certificates once: the handshake settles them, and nothing changes them after it. */
    settled(name, read) {
      if (this.certificates?.[name]) return this.certificates[name];
      if (!this.id) return undefined;
      const found = read(this.id);
      if (this.established && found) (this.certificates ??= {})[name] = found;
      return found;
    }
    ownCertificate() {
      return this.settled('own', (id) => {
        const der = native.ownCertificate(id);
        return der && readCertificate(der);
      });
    }
    /** What the peer sent, only the first of it, or all with what leads on to its anchor. */
    peerCertificates(all) {
      return this.settled(all ? 'all' : 'first', (id) => {
        const chain = native.peerChain(id, false);
        if (chain.length === 0) return undefined;
        if (!all) return [readCertificate(chain[0])];
        const verified = native.peerChain(id, true), last = fromDer(chain.at(-1));
        const at = verified.findIndex(der => last.equals(der));
        return (at < 0 ? chain : [...chain, ...verified.slice(at + 1)]).map(readCertificate);
      }) ?? [];
    }

    constructor(socket, carrier) {
      this.socket = socket;
      this.carrier = carrier;
      carrier._tlsConn = this;
      carrier.on('data', onCarrierData);
      carrier.on('drain', onCarrierDrain);
      carrier.on('end', onCarrierEnd);
      carrier.on('error', onCarrierError);
      carrier.on('close', onCarrierClose);
    }

    /** Begins to speak. */
    start() {
      if (this.id || this.closed) return;
      const { socket } = this;
      const { isServer, server } = socket;
      const requestCert = isServer && Boolean(socket._requestCert);
      const id = socket[kOptions].adopted ?? native.open(isServer, idOf(socket[kContext].context), JSON.stringify({
        server_name: isServer ? '' : untilNul(socket.servername || ''),
        ask_sni: isServer && Boolean(socket._SNICallback || server?.[kContexts]?.size),
        ask_alpn: isServer && Boolean(socket._ALPNCallback),
        ask_verify: !isServer,
        request_cert: requestCert,
        require_cert: requestCert && socket._rejectUnauthorized,
        keylog: keylogPath !== undefined || socket.listenerCount('keylog') > 0 || server?.listenerCount('keylog') > 0,
        max_fragment: socket[kOptions].maxFragment ?? 16384,
      }), socket.ALPNProtocols ?? noBytes, isServer ? noBytes : sessionBytes(socket[kOptions].session));
      if (typeof id !== 'number') return void socket.destroy(new Error('Failed to create a TLS session'));
      this.id = id;
      releaseSession.register(this, id, this);
      native.start(id);
      if (this.early && this.early.length > 0) {
        const queued = this.early;
        this.early = null;
        for (let i = 0; i < queued.length; i++) native.feed(id, queued[i]);
      }
      this.carrier.resume?.();
      this.step();
    }

    get info() {
      if (this.known) return this.known;
      if (!this.id) return undefined;
      const info = JSON.parse(native.info(this.id));
      if (this.established) this.known = info;
      return info;
    }

    /** Handles what the engine has to say. Listeners may come back here: what they cause is handled after them. */
    step() {
      if (this.stepping) {
        this.again = true;
        return;
      }
      this.stepping = true;
      let done = false;
      try {
        do {
          this.again = false;
          if (this.id) this.turn(native.status(this.id));
        } while (this.again);
        done = true;
      } finally {
        this.stepping = false;
        // A listener threw. If the program goes on, so does this.
        if (!done && this.id) setImmediate(() => this.step());
      }
    }

    turn(bits) {
      const { socket } = this;
      if (bits & OUTPUT && !(bits & (WAIT_VERIFY | REJECTED))) this.send();
      if (bits & KEYLOG) this.tellSecrets();
      if (!this.id) return;
      if (bits & WAIT_SNI) return this.askServerName();
      if (bits & WAIT_ALPN) return this.askProtocol();
      if (bits & WAIT_VERIFY) return this.judge();
      let justEstablished = false;
      if (bits & CONNECTED && !this.established) {
        this.established = true;
        justEstablished = true;
        if (socket.isServer) finishServer(socket, this);
        else finishClient(socket, this);
        if (!this.id) return;
        if (socket._paused) this.carrier.pause?.();
        socket._flushWrites();
      }
      while (this.id && this.established && this.sessions < bits >>> SESSIONS) {
        this.sessions++;
        const session = native.session(this.id);
        if (session) socket.emit('session', fromDer(session));
      }
      if (!this.id) return;
      if (justEstablished && (bits & (PLAIN | READ_CLOSED)) && !(bits & (FAILED | REJECTED))) {
        queueMicrotask(() => { if (this.id && !this.closed) this.step(); });
        return;
      }
      if (bits & PLAIN && !socket._paused) {
        const bytes = native.takePlain(this.id);
        if (bytes.length > 0) socket[kDeliver](fromDer(bytes));
        if (!this.id) return;
      }
      if (bits & (FAILED | REJECTED)) return this.failed();
      if (bits & READ_CLOSED && native.pending(this.id) === 0) this.end();
    }

    send(callback) {
      const bytes = native.takeOutput(this.id);
      const { carrier } = this;
      if (bytes.length === 0 || carrier.destroyed || carrier.writableEnded) return void callback?.();
      if (carrier.write(fromDer(bytes), callback) === false) this.congested = true;
    }

    /** `done` hears when the carrier has it. */
    write(bytes, done) {
      if (native.write(this.id, bytes) < 0) return void done(codedError(Error, 'EPIPE', 'write EPIPE'));
      this.send(done);
    }

    feed(bytes) {
      if (this.closed) return;
      if (!this.id) { (this.early ??= []).push(bytes); return; }
      const { socket } = this;
      if (socket._timeoutMs > 0) socket._resetTimeout();
      native.feed(this.id, bytes);
      this.step();
    }

    tellSecrets() {
      const { socket } = this;
      const text = fromDer(native.takeKeylog(this.id));
      for (let at = 0; at < text.length;) {
        const next = text.indexOf(10, at) + 1 || text.length;
        const line = Buffer.from(text.subarray(at, next));
        at = next;
        socket.emit('keylog', line);
        if (keylogPath !== undefined) appendKeylog(line);
        socket.server?.emit('keylog', line, socket);
      }
    }

    // Questions of the handshake

    askServerName() {
      if (this.asked & WAIT_SNI) return;
      this.asked |= WAIT_SNI;
      const { socket } = this;
      const { server, _SNICallback: callback } = socket;
      const { servername } = this.info;
      let answered = false;
      const resolve = (error, context) => {
        if (answered) return;
        answered = true;
        if (!this.id) return;
        if (error) return this.refuse(error instanceof Error ? error : Object.assign(new Error('SNI callback error'), { reason: error }));
        const chosen = context ?? selectServerName(server?.[kContexts] ?? [], servername);
        const id = chosen ? idOf(chosen.context || chosen) : 0;
        if (id === undefined) return this.refuse(codedError(TypeError, 'ERR_TLS_INVALID_CONTEXT', 'Invalid SNI context'));
        native.resolveSni(this.id, id);
        this.step();
      };
      // Before the map of names, as a callback replaces what Node does with them.
      if (!callback || !servername) return resolve(null);
      try {
        callback.call(server ?? socket, servername, resolve);
      } catch (error) {
        resolve(error ?? new Error('SNI callback error'));
      }
    }

    askProtocol() {
      if (this.asked & WAIT_ALPN) return;
      this.asked |= WAIT_ALPN;
      const { socket } = this;
      const wire = fromDer(native.offeredAlpn(this.id));
      const offered = [];
      for (let i = 0; i < wire.length; i += 1 + wire[i]) offered.push(wire.subarray(i + 1, i + 1 + wire[i]));
      const protocols = offered.map(name => name.toString('ascii'));
      let result;
      try {
        result = socket._ALPNCallback.call(socket, { servername: this.info.servername || false, protocols });
      } catch (error) {
        return this.refuse(error);
      }
      if (!this.id) return;
      const at = protocols.indexOf(result);
      if (result !== undefined && at < 0) {
        return this.refuse(codedError(TypeError, 'ERR_TLS_ALPN_CALLBACK_INVALID_RESULT', `ALPN callback returned a value (${result}) that did not match any of the client's offered protocols (${protocols.join(', ')})`));
      }
      native.resolveAlpn(this.id, offered[at]);
      this.again = true;
      this.step();
    }

    /** Decides on the certificate of a server, before anything of ours that proves who we are goes out. */
    judge() {
      const refusal = this.examine();
      if (!this.id) return;
      native.resolveVerify(this.id, refusal === undefined);
      if (refusal) return this.refuse(refusal);
      this.again = true;
    }

    /** What is wrong with the peer, if that is a reason to turn it down. */
    examine() {
      const { socket } = this;
      const { verify, resumed, peerCertificates } = this.info;
      this.examined = true;
      if (verify) this.verifyError = verifyFailure(verify);
      else if (socket.isServer) {
        if (peerCertificates === 0) this.verifyError = verifyFailure({ code: 'UNABLE_TO_GET_ISSUER_CERT', reason: 'unable to get issuer certificate' });
      } else if (!socket[kOptions].standalone) {
        // Also of a session that is resumed, which may have been for another name.
        const { checkServerIdentity: check, hostname } = socket[kOptions];
        try {
          this.verifyError = check(hostname, socket.getPeerCertificate(check !== checkServerIdentity)) || undefined;
        } catch (error) {
          this.verifyError = error;
          return error;
        }
      }
      return socket._rejectUnauthorized ? this.verifyError : undefined;
    }

    // Its end

    /** Turns the peer down, which hears nothing more. */
    refuse(error) {
      const { socket } = this;
      socket.authorized = false;
      socket.authorizationError = error.code || error.message;
      socket.destroy(error);
    }

    /** The engine gave up. If there is an alert to send, the carrier still does. */
    failed() {
      const { socket } = this;
      const { failure } = this.info ?? {};
      this.known = undefined;
      const text = JSON.parse(native.info(this.id)).failure ?? failure;
      this.parting = true;
      socket.destroy(tlsHandshakeError(opensslError(text ?? 'TLS handshake failed', 'EPROTO')));
    }

    end() {
      if (this.ended || this.closed) return;
      this.ended = true;
      const { socket } = this;
      if (!this.established) return this.disconnected();
      socket._readableEnded = true;
      socket.emit('end');
      if (this.lost) socket._closeNative(false);
      else if (socket._writableFinished) closeSoon(socket);
    }

    /** The peer left during the handshake. */
    disconnected() {
      const { socket } = this;
      if (socket._destroyed) return;
      if (socket.isServer) return void socket.destroy(new ConnResetException('socket hang up'));
      const { path, host, port, localAddress } = socket[kOptions];
      const error = new ConnResetException('Client network socket disconnected before secure TLS connection was established');
      socket.destroy(Object.assign(error, { path, host, port, localAddress }));
    }

    /** The peer sends no more. Without close_notify that is still an end, as in Node, once the handshake is over. */
    onCarrierEnd() {
      if (this.closed) return;
      if (this.id && this.established && native.pending(this.id) > 0) this.endsLater = true;
      else this.end();
    }

    onCarrierError(error) {
      if (this.closed) return;
      this.socket.destroy(error);
    }

    onCarrierClose() {
      if (this.closed) return;
      if (!this.established) return this.disconnected();
      if (this.id && !this.ended && native.pending(this.id) > 0) this.lost = this.endsLater = true;
      else this.socket._closeNative(false);
    }

    /** The reader goes on. */
    resumed() {
      if (this.closed || !this.established) return;
      this.carrier.resume?.();
      this.step();
      if (this.endsLater && this.id && !this.socket._paused && native.pending(this.id) === 0) this.end();
    }

    /** Says that nothing follows. */
    shutdown() {
      const { socket, carrier } = this;
      native.shutdown(this.id);
      this.send();
      const finished = () => {
        if (socket._destroyed || socket._writableFinished) return;
        socket._writableFinished = true;
        socket.emit('finish');
        if (socket._readableEnded) closeSoon(socket);
      };
      const later = () => nextTick(finished);
      if (carrier.destroyed || carrier.writableEnded) later();
      else carrier.end(later);
    }

    close() {
      if (this.closed) return;
      const { id, carrier } = this;
      if (id) {
        // What was agreed on can still be asked for.
        if (this.established) this.known = this.info;
        const rest = this.parting ? native.takeOutput(id) : noBytes;
        if (rest.length > 0 && !carrier.destroyed && !carrier.writableEnded) carrier.write(fromDer(rest));
        releaseSession.unregister(this);
        native.release(id);
        this.id = 0;
      }
      this.closed = true;
      this.early = null;
      this.certificates = undefined;
      if (carrier) {
        if (carrier._tlsConn === this) carrier._tlsConn = null;
        if (carrier._tlsSocket === this.socket) carrier._tlsSocket = null;
        carrier.removeListener('data', onCarrierData);
        carrier.removeListener('drain', onCarrierDrain);
        carrier.removeListener('end', onCarrierEnd);
        carrier.removeListener('error', onCarrierError);
        carrier.removeListener('close', onCarrierClose);
      }
      this.socket = null;
      this.carrier = null;
      if (!carrier || carrier.destroyed) return;
      if (this.reset && typeof carrier.resetAndDestroy === 'function') carrier.resetAndDestroy();
      else if (this.parting && !carrier.writableFinished) {
        const destroyCarrier = () => carrier.destroy();
        carrier.once('finish', destroyCarrier);
        // From a peer that does not listen.
        const patience = setTimeout(destroyCarrier, 2000);
        patience.unref?.();
        carrier.once('close', () => clearTimeout(patience));
        if (!carrier.writableEnded) carrier.end();
      } else carrier.destroy();
    }
  }

  Object.assign(Connection.prototype, {
    id: 0,
    established: false,
    ended: false,
    closed: false,
    congested: false,
    lost: false,
    endsLater: false,
    examined: false,
    verifyError: undefined,
    asked: 0,
    sessions: 0,
    known: undefined,
    early: null,
    stepping: false,
    again: false,
  });

  function closeSoon(socket) {
    setImmediate(() => { if (!socket._destroyed) socket._closeNative(false); });
  }

  function finishClient(socket, connection) {
    const refusal = connection.examined ? undefined : connection.examine();
    if (refusal) return connection.refuse(refusal);
    const { verifyError, info } = connection;
    socket.secureConnecting = false;
    socket._securePending = false;
    socket._secureEstablished = true;
    socket.alpnProtocol = protocolName(info.alpn);
    socket.authorized = verifyError === undefined;
    socket.authorizationError = verifyError ? verifyError.code || verifyError.message : null;
    if (!socket[kOptions].standalone) socket.emit('secureConnect');
    if (!socket._destroyed) socket.emit('secure');
  }

  function finishServer(socket, connection) {
    const { server } = socket;
    const { info } = connection;
    clearTimeout(connection.patience);
    if (socket._requestCert) {
      const refusal = connection.examine();
      if (refusal) return connection.refuse(refusal);
      const { verifyError } = connection;
      socket.authorized = verifyError === undefined;
      if (verifyError) socket.authorizationError = verifyError.code || verifyError.message;
    }
    socket.secureConnecting = false;
    socket._securePending = false;
    socket._secureEstablished = true;
    socket.servername = info.servername || false;
    socket.alpnProtocol = protocolName(info.alpn);
    if (socket[kOptions].accepted) {
      if (server._pauseOnConnect) {
        socket._paused = true;
        socket._pauseOnConnectLocked = true;
      }
      socket._releaseControl();
      server.emit('secureConnection', socket);
      if (socket._destroyed) return;
    }
    socket.emit('secure');
  }

  // Sockets

  const passedOn = ['lookup', 'connectionAttempt', 'connectionAttemptFailed', 'connectionAttemptTimeout'];

  class TLSSocketImpl extends NetSocket {
    constructor(socket, options) {
      const wraps = isStream(socket);
      if (socket != null && !wraps && socket instanceof EventEmitter) throw wrongType('socket', 'Duplex', socket);
      if (!wraps) options ||= socket || {};
      options ||= {};
      const below = wraps ? socket : options.socket;
      const { signal, onread, highWaterMark, readableHighWaterMark, writableHighWaterMark } = options;
      const server = options[kServer];
      super({
        allowHalfOpen: Boolean(server ? server._allowHalfOpen : isStream(below) ? below instanceof NetSocket && below.allowHalfOpen : options.allowHalfOpen),
        ...(signal === undefined ? {} : { signal }), ...(onread ? { onread } : {}),
        highWaterMark: highWaterMark ?? 65536, ...(readableHighWaterMark === undefined ? {} : { readableHighWaterMark }), ...(writableHighWaterMark === undefined ? {} : { writableHighWaterMark }),
      });
      const isServer = Boolean(options.isServer || server);
      this.encrypted = true;
      this.isServer = isServer;
      this.server = server ?? options.server;
      this.servername = null;
      this.alpnProtocol = null;
      this.authorized = false;
      this.authorizationError = null;
      this.secureConnecting = true;
      this._secureEstablished = false;
      this._securePending = true;
      this._controlReleased = false;
      this.ALPNProtocols = undefined;
      this._SNICallback = this._ALPNCallback = undefined;
      this[kReported] = false;
      this[kOptions] = {};
      this.on('error', this._tlsError);
      if (server) {
        this[kContext] = server._sharedCreds;
        this[kOptions].accepted = true;
        this._requestCert = server._requestCert;
        this._rejectUnauthorized = server._rejectUnauthorized;
        this.ALPNProtocols = server.ALPNProtocols;
        this._SNICallback = server._SNICallback;
        this._ALPNCallback = server._ALPNCallback;
        this.on('error', reportToServer);
        this.on('close', hadError => { if (!hadError) reportToServer.call(this, new ConnResetException('socket hang up')); });
      } else {
        const { secureContext, requestCert, rejectUnauthorized, checkServerIdentity: check, ALPNProtocols, ciphers } = options;
        if (check !== undefined) validateFunction(check, 'options.checkServerIdentity');
        if (isServer) readServerCallbacks(this, options);
        if (ciphers) validateCiphers(ciphers);
        if (ALPNProtocols) convertALPNProtocols(ALPNProtocols, this);
        if (secureContext && idOf(secureContext.context) === undefined) throw codedError(TypeError, 'ERR_TLS_INVALID_CONTEXT', 'context must be a SecureContext');
        this[kContext] = secureContext || new InternalSecureContext(options, true);
        this._requestCert = isServer ? Boolean(requestCert) : true;
        this._rejectUnauthorized = isServer ? Boolean(rejectUnauthorized) : rejectUnauthorized === undefined ? rejectsByDefault() : rejectUnauthorized !== false;
        this[kOptions] = { checkServerIdentity: check ?? checkServerIdentity, session: options.session, adopted: options[kAdopted] };
      }
      if (!wraps) return;
      if (isServer) this[kAttach](socket);
      else {
        this[kOptions].standalone = true;
        if (options.servername) this.servername = options.servername;
        this[kAttach](socket);
      }
    }

    get _handle() {
      if (this._customHandle !== undefined) return this._customHandle;
      const conn = this[kConnection];
      if (!conn) return null;
      const h = new Handle(this, conn);
      h._parentWrap = this;
      this._customHandle = h;
      return h;
    }
    set _handle(v) {
      if (v !== null || this[kConnection]) this._customHandle = v;
    }
    get autoSelectFamilyAttemptedAddresses() {
      return this._parent ? this._parent.autoSelectFamilyAttemptedAddresses : this._autoSelectFamilyAttemptedAddresses;
    }
    set autoSelectFamilyAttemptedAddresses(v) {
      this._autoSelectFamilyAttemptedAddresses = v;
    }

    /** From here on `carrier` has the bytes. */
    [kAttach](carrier) {
      this._parent = carrier;
      // Its end is ours to answer.
      const isSocket = carrier instanceof NetSocket;
      if (isSocket) carrier.allowHalfOpen = true;
      const connection = new Connection(this, carrier);
      this[kConnection] = connection;
      if (this.isServer && this.server?._handshakeTimeout > 0) {
        connection.patience = setTimeout(() => {
          if (connection.established || connection.closed) return;
          this.destroy(codedError(Error, 'ERR_TLS_HANDSHAKE_TIMEOUT', 'TLS handshake timeout'));
        }, this.server._handshakeTimeout);
        connection.patience.unref?.();
        this.once('close', () => clearTimeout(connection.patience));
      }
      const connected = () => {
        for (const name of ['localAddress', 'localPort', 'localFamily', 'remoteAddress', 'remotePort', 'remoteFamily']) {
          if (carrier[name] !== undefined) this[name] = carrier[name];
        }
        this.pending = false;
      };
      if (carrier.connecting) {
        this.connecting = this.pending = true;
        carrier._tlsSocket = this;
        for (let i = 0; i < passedOnFns.length; i++) carrier.on(passedOnFns[i][0], passedOnFns[i][1]);
        carrier.once('connect', () => {
          if (this._destroyed) return;
          this.connecting = false;
          connected();
          if (this._timeoutMs > 0) this._resetTimeout();
          this.emit('connect');
          this.emit('ready');
          connection.start();
        });
        return;
      }
      connected();
      if (carrier.destroyed) return void nextTick(() => connection.onCarrierClose());
      // Not before the listeners of who made this.
      nextTick(() => connection.start());
    }

    connect(...args) {
      const { opts, cb } = normalizeConnectArgs(args);
      return dial(this, opts, cb);
    }

    // Reading

    [kDeliver](bytes) {
      const { length } = bytes;
      this.bytesRead += length;
      if (typeof this._onread?.callback === 'function') {
        for (let at = 0; at < length;) {
          const { buffer, callback } = this._onread;
          const target = typeof buffer === 'function' ? buffer() : buffer;
          if (!(target?.byteLength > 0)) return;
          const count = Math.min(length - at, target.byteLength);
          target.set(bytes.subarray(at, at + count), 0);
          at += count;
          if (callback(count, target) === false) this.pause();
        }
        return;
      }
      if (this.listenerCount('data') > 0 && this._readChunks.length === 0) {
        const payload = this._decodeNetChunk(bytes);
        if (payload !== '') this.emit('data', payload);
        return;
      }
      this._readChunks.push(bytes);
      this._readByteLen += length;
      if (this.listenerCount('data') > 0) this._drainReadChunksToData();
      else if (this.listenerCount('readable') > 0) this.emit('readable');
    }

    pause() {
      super.pause();
      const connection = this[kConnection];
      if (connection?.established) connection.carrier?.pause?.();
      return this;
    }
    resume() {
      super.resume();
      const connection = this[kConnection];
      if (connection && !this._paused) queueMicrotask(() => { if (!this._paused) connection.resumed(); });
      return this;
    }

    // Writing

    write(chunk, encoding, callback) {
      if (typeof encoding === 'function') {
        callback = encoding;
        encoding = undefined;
      }
      if ((typeof chunk !== 'string' && !ArrayBuffer.isView(chunk)) || this._destroyed || this._writableEnded || this._corked > 0) return super.write(chunk, encoding, callback);
      const buf = typeof chunk === 'string' ? Buffer.from(chunk, encoding === 'buffer' ? 'utf8' : encoding) : viewOf(chunk);
      this._writeQueue.push({ buf, cb: callback });
      this._writeQueueBytes += buf.byteLength;
      this._flushWrites();
      if (this._destroyed) return false;
      if (this.writableLength < this.writableHighWaterMark) return true;
      this._needDrain = true;
      return false;
    }
    uncork() {
      super.uncork();
      this._flushWrites();
    }

    _flushWrites() {
      const connection = this[kConnection];
      if (!connection?.established || !connection.id || this._destroyed || this._corked > 0 || this._flushingWrites) return;
      this._flushingWrites = true;
      try {
        const queue = this._writeQueue;
        while (queue.length > 0 && !connection.congested && connection.id) {
          const { buf, cb } = queue[0];
          const from = this._writeOffset;
          const to = Math.min(buf.byteLength, from + batch);
          const isLast = to === buf.byteLength;
          if (isLast) queue.shift();
          this._writeOffset = isLast ? 0 : to;
          const done = error => {
            const size = to - from;
            this._writeQueueBytes = Math.max(0, this._writeQueueBytes - size);
            if (!error) this._bytesWritten += size;
            if (this._timeoutMs > 0) this._resetTimeout();
            if (isLast && typeof cb === 'function') cb(error || null);
            if (error || this._destroyed || !this._needDrain || this._writeQueueBytes > 0) return;
            this._needDrain = false;
            this.emit('drain');
          };
          // Never at once, so that what a program writes in one go counts until then.
          let isNow = true;
          const later = error => (isNow ? nextTick(done, error) : done(error));
          if (from === to) later();
          else connection.write(buf.subarray(from, to), later);
          isNow = false;
        }
        if (this._wantEnd && queue.length === 0 && !this._shutdownSent && connection.id) {
          this._shutdownSent = true;
          connection.shutdown();
        }
      } finally {
        this._flushingWrites = false;
      }
    }

    end(chunk, encoding, callback) {
      if (typeof chunk === 'function') [chunk, encoding, callback] = [undefined, undefined, chunk];
      else if (typeof encoding === 'function') [encoding, callback] = [undefined, encoding];
      if (typeof callback === 'function') this.once('finish', callback);
      if (chunk !== undefined && chunk !== null) this.write(chunk, encoding);
      this._writableEnded = true;
      this._wantEnd = true;
      if (this._corked > 0) {
        this._corked = 0;
        this._flushCorkedQueue();
      }
      this._flushWrites();
      return this;
    }

    // Its end

    _closeNative(hadError) {
      if (this._destroyed) return;
      super._closeNative(hadError);
      this[kConnection]?.close();
    }
    resetAndDestroy() {
      const connection = this[kConnection];
      if (connection && !this._destroyed) connection.reset = true;
      return this.destroy(connection || this.connecting ? undefined : codedError(Error, 'ERR_SOCKET_CLOSED', 'Socket is closed'));
    }
    /** Of the handshake it is the server that hears, by 'tlsClientError'. */
    _tlsError(error) {
      this.emit('_tlsError', error);
      return this._controlReleased ? error : null;
    }
    _emitTLSError(error) {
      const own = this._tlsError(error);
      if (own) this.emit('error', own);
    }
    _releaseControl() {
      if (this._controlReleased) return false;
      this._controlReleased = true;
      this.removeListener('error', this._tlsError);
      return true;
    }
    _onTimeout() { this.emit('timeout'); }

    // The socket below

    get readyState() {
      if (this.connecting) return 'opening';
      if (this._destroyed || !this[kConnection] || (this._readableEnded && this._writableEnded)) return 'closed';
      return this._readableEnded ? 'writeOnly' : this._writableEnded ? 'readOnly' : 'open';
    }
    address() { return this[kConnection]?.carrier?.address?.() ?? {}; }
    ref() {
      super.ref();
      this[kConnection]?.carrier?.ref?.();
      return this;
    }
    unref() {
      super.unref();
      this[kConnection]?.carrier?.unref?.();
      return this;
    }

    // What was agreed on

    get ssl() {
      if (this._destroyed || !this[kConnection]) return null;
      return { verifyError: () => this.verifyError(), fd: this._handle.fd };
    }
    verifyError() { return this[kConnection]?.verifyError ?? null; }
    getProtocol() {
      const connection = this[kConnection];
      return connection && !connection.closed ? versionName(connection.info?.version) ?? 'TLSv1.2' : null;
    }
    getCipher() { return this[kConnection]?.info?.cipher ?? undefined; }
    getEphemeralKeyInfo() {
      const connection = this[kConnection];
      // As with BoringSSL, whose behavior the engine has, it is not known.
      return this.isServer || !connection || connection.closed ? null : { type: undefined, name: undefined, size: undefined };
    }
    getSharedSigalgs() { return []; }
    isSessionReused() { return this[kConnection]?.info?.resumed ?? false; }
    getSession() {
      const id = this[kConnection]?.id;
      const session = id ? native.session(id) : undefined;
      if (session) return fromDer(session);
      const { session: given } = this[kOptions];
      return given == null ? undefined : fromDer(sessionBytes(given));
    }
    getTLSTicket() {
      const session = this.isServer ? undefined : this.getSession();
      const ticket = session && native.ticketOf(session);
      return ticket ? fromDer(ticket) : undefined;
    }
    getFinished() { return finishedOf(this, false); }
    getPeerFinished() { return finishedOf(this, true); }
    getCertificate() {
      const connection = this[kConnection];
      if (!connection || connection.closed) return null;
      const own = connection.ownCertificate();
      return (own && legacyCertificate(own)) ?? {};
    }
    getPeerCertificate(detailed) {
      const connection = this[kConnection];
      if (!connection || connection.closed) return null;
      if (!detailed) {
        const certs = connection.certificates;
        const chain = (certs !== undefined && certs.first !== undefined) ? certs.first : connection.peerCertificates(false);
        return chain.length === 0 ? {} : legacyCertificate(chain[0]);
      }
      const chain = connection.peerCertificates(true);
      if (chain.length === 0) return {};
      const certificates = chain.map(legacyCertificate);
      certificates.forEach((certificate, i) => {
        const issuer = certificates[i + 1] ?? (JSON.stringify(certificate.issuer) === JSON.stringify(certificate.subject) ? certificate : undefined);
        if (issuer) certificate.issuerCertificate = issuer;
      });
      return certificates[0];
    }
    getX509Certificate() {
      const { id } = this[kConnection] ?? {};
      const der = id ? native.ownCertificate(id) : undefined;
      return der ? new builtins.crypto.X509Certificate(fromDer(der)) : undefined;
    }
    getPeerX509Certificate() {
      const certificate = this.getPeerCertificate(true);
      if (!certificate?.raw) return undefined;
      const convert = ({ raw, issuerCertificate }, own) => {
        const x509 = new builtins.crypto.X509Certificate(raw);
        if (issuerCertificate && issuerCertificate !== own) {
          Object.defineProperty(x509, 'issuerCertificate', { __proto__: null, value: convert(issuerCertificate, issuerCertificate), configurable: true, enumerable: false });
        }
        return x509;
      };
      return convert(certificate, certificate);
    }
    exportKeyingMaterial(length, label, context) {
      validateInteger(length, 'length', 1, 4294967295);
      validateString(label, 'label');
      if (context !== undefined) validateBuffer(context, 'context');
      const { id } = this[kConnection] ?? {};
      if (!id || !this._secureEstablished) throw codedError(Error, 'ERR_TLS_INVALID_STATE', 'TLS socket connection must be securely established');
      const bytes = context === undefined ? native.exportKey(id, length, label) : native.exportKey(id, length, label, viewOf(context));
      if (!bytes) throw new Error('Failed to export keying material');
      return fromDer(bytes);
    }

    // What can be asked for before the handshake

    setServername(name) {
      validateString(name, 'name');
      if (this.isServer) throw codedError(Error, 'ERR_TLS_SNI_FROM_SERVER', 'Cannot issue SNI from a TLS server-side socket');
      this.servername = name;
      if (name) this[kOptions].hostname = name;
    }
    setSession(session) { if (!this.isServer) this[kOptions].session = session; }
    setKeyCert(context) {
      const own = context?.context ? context : new InternalSecureContext(context, true);
      // The engine reads its context when it starts.
      if (this[kConnection]?.id) throw codedError(Error, 'ERR_TLS_INVALID_STATE', 'The certificate of a connection cannot change after its handshake began');
      this[kContext] = { context: contextWith(native.contextWithIdentities(idOf(this[kContext].context), idOf(own.context)), true) };
    }
    setMaxSendFragment(size) {
      validateInteger(size, 'size', -2147483648, 2147483647);
      if (size < 512 || size > 16384 || this._destroyed) return false;
      this[kOptions].maxFragment = size;
      const { id } = this[kConnection] ?? {};
      return id ? native.setMaxFragment(id, size) : true;
    }
    enableTrace() {}
    disableRenegotiation() { this[kOptions].fixed = true; }
    renegotiate(options, callback) {
      if (options === null || typeof options !== 'object') throw wrongType('options', 'object', options);
      if (callback !== undefined) validateFunction(callback, 'callback');
      if (this._destroyed) return undefined;
      const error = this[kOptions].fixed
        ? codedError(Error, 'ERR_TLS_RENEGOTIATION_DISABLED', 'TLS session renegotiation disabled for this socket')
        : codedError(Error, 'ERR_TLS_RENEGOTIATION_UNSUPPORTED', 'TLS session renegotiation is unsupported by this TLS implementation');
      if (callback !== undefined) nextTick(callback, error);
      return false;
    }
  }

  function finishedOf(socket, peer) {
    const { id, info } = socket[kConnection] ?? {};
    // As in BoringSSL, none for TLS 1.3.
    const message = id && info.version < 0x304 ? native.finished(id, peer) : undefined;
    return message ? fromDer(message) : undefined;
  }

  /** What there is behind `_handle`, which programs look at. */
  class Handle {
    #socket;
    #connection;
    reading = true;
    constructor(socket, connection) {
      this.#socket = socket;
      this.#connection = connection;
    }
    get fd() { return this.#connection.carrier?._handle?.fd ?? -1; }
    get writeQueueSize() { return this.#socket._writeQueueBytes; }
    get bytesRead() { return this.#socket.bytesRead; }
    get bytesWritten() { return this.#socket.bytesWritten; }
    get authorized() { return this.#socket.authorized; }
    getAuthorizationError() { return this.#connection.verifyError ?? null; }
    getServername() { return this.#connection.info?.servername || undefined; }
    getSession() { return this.#socket.getSession(); }
    ref() { this.#socket.ref(); }
    unref() { this.#socket.unref(); }
    close(callback) {
      this.#socket.destroy();
      if (typeof callback === 'function') queueMicrotask(callback);
    }
    setNoDelay(on) {
      this.#connection.carrier?.setNoDelay?.(on);
      return 0;
    }
    setKeepAlive(on, seconds) {
      this.#connection.carrier?.setKeepAlive?.(on, seconds * 1000);
      return 0;
    }
  }

  /** Until the server gives a socket away, what goes wrong with it is the server's to tell, once. */
  function reportToServer(error) {
    if (this._controlReleased || this[kReported]) return;
    this[kReported] = true;
    this.server?.emit('tlsClientError', error, this);
  }

  function TLSSocket(socket, options) { return Reflect.construct(TLSSocketImpl, [socket, options], new.target || TLSSocket); }
  TLSSocket.prototype = TLSSocketImpl.prototype;
  Object.setPrototypeOf(TLSSocket, NetSocket);
  TLSSocketImpl.prototype.constructor = TLSSocket;

  // Clients

  /** (options, callback), (port, host, options, callback) or (path, options, callback), each with less. */
  function normalizeConnectArgs(args) {
    if (Array.isArray(args[0])) args = args[0];
    const cb = args.find(arg => typeof arg === 'function');
    const given = args.filter(arg => typeof arg !== 'function');
    const [first, second] = given;
    const extra = given.find((arg, i) => i > 0 && arg !== null && typeof arg === 'object');
    let opts;
    if (first !== null && typeof first === 'object') opts = { ...first, ...extra };
    else if (typeof first === 'string' && !/^\d+$/.test(first)) opts = { ...extra, path: first };
    else opts = { ...extra, port: first, ...(typeof second === 'string' ? { host: second } : {}) };
    return { opts, cb };
  }

  /** `listener` as it would run now, with the stores of every AsyncLocalStorage. */
  function inCurrentContext(listener) {
    const storage = builtins.async_hooks?.AsyncLocalStorage;
    return storage?._hasActiveContext?.() ? storage.bind(listener) : listener;
  }

  function connectTls(...args) {
    const { opts, cb } = normalizeConnectArgs(args);
    if (Object.hasOwn(opts, 'checkServerIdentity')) validateFunction(opts.checkServerIdentity, 'options.checkServerIdentity');
    if (opts.servername && isIP(opts.servername)) throw wrongValue('options.servername', opts.servername, 'Setting the TLS ServerName to an IP address is not permitted.');
    const socket = new TLSSocket(null, opts);
    socket._releaseControl();
    if (opts.timeout) socket.setTimeout(opts.timeout);
    return dial(socket, opts, cb);
  }

  function dial(socket, options, listener) {
    const { socket: below, timeout: _timeout, signal: _signal, onread: _onread, ...rest } = options;
    if (below != null && !isStream(below)) throw new TypeError('socket must be an instance of net.Socket or Duplex');
    const host = options.host ?? options.hostname;
    const own = socket[kOptions];
    if (options.rejectUnauthorized !== undefined) socket._rejectUnauthorized = options.rejectUnauthorized !== false;
    if (options.checkServerIdentity !== undefined) {
      validateFunction(options.checkServerIdentity, 'options.checkServerIdentity');
      own.checkServerIdentity = options.checkServerIdentity;
    }
    const asked = options.servername ?? socket.servername ?? socket[kContext].servername;
    // An address has no place in SNI.
    socket.servername = asked ?? (host && !isIP(host) ? host : '');
    Object.assign(own, {
      path: options.path, host, port: options.port, localAddress: options.localAddress,
      session: options.session ?? own.session, hostname: asked || host || below?._host || 'localhost',
    });
    Object.defineProperty(socket, kConnectOptions, {
      value: { ...options, servername: socket.servername },
      writable: true, configurable: true, enumerable: false,
    });
    if (listener) socket.once('secureConnect', inCurrentContext(listener));
    socket._releaseControl();
    if (socket._destroyed || socket._aborted) return socket;
    let carrier = below;
    if (!carrier) {
      carrier = new NetSocket({ allowHalfOpen: true });
      // Before the listeners of the connection, which end with the first error.
      carrier.connect({ ...rest, ...(host === undefined ? {} : { host }) });
      if (!carrier.connecting) carrier.connecting = true;
    }
    socket[kAttach](carrier);
    if (!socket._refd) carrier.unref?.();
    return socket;
  }

  // Servers

  /** Options of a server that are also its properties. */
  function initServer(server, options) {
    const own = options instanceof InternalSecureContext ? {} : options;
    readServerCallbacks(server, own);
    server._requestCert = own.requestCert === true;
    server._rejectUnauthorized = own.rejectUnauthorized !== false;
    server.ALPNProtocols = undefined;
    if (own.ALPNProtocols) convertALPNProtocols(own.ALPNProtocols, server);
    server[kContexts] = new Map();
    const { handshakeTimeout = 120_000 } = own;
    if (typeof handshakeTimeout !== 'number') throw wrongType('options.handshakeTimeout', 'number', handshakeTimeout);
    server._handshakeTimeout = handshakeTimeout;
    if (own.ticketKeys !== undefined && own.ticketKeys !== null) validateTicketKeys(own.ticketKeys, 'options.ticketKeys');
    const shared = builtins._homeClusterTlsTicketKeysHex;
    server._ticketKeys = own.ticketKeys ? Buffer.from(viewOf(own.ticketKeys)) : typeof shared === 'string' && shared.length === 96 ? Buffer.from(shared, 'hex') : builtins.crypto.randomBytes(48);
    server.setSecureContext(options);
    server.on('connection', stream => {
      if (!isStream(stream) || stream[kConnection]?.socket.server === server) return;
      new TLSSocket(stream, { [kServer]: server });
    });
  }
  function validateTicketKeys(keys, name) {
    if (!ArrayBuffer.isView(keys)) throw wrongType(name, bufferTypes, keys);
    if (keys.byteLength !== 48) throw wrongValue(name, keys, 'must be exactly 48 bytes');
  }

  const serverMethods = {
    addContext(hostname, context) {
      if (!hostname) throw codedError(Error, 'ERR_TLS_REQUIRED_SERVER_NAME', '"servername" is required parameter for Server.addContext');
      if (typeof hostname !== 'string') throw new TypeError('hostname must be a string');
      if (!(context instanceof InternalSecureContext)) context = new InternalSecureContext(context, true);
      // To the end: the last one of a name counts.
      this[kContexts].delete(hostname);
      this[kContexts].set(hostname, context);
    },
    setSecureContext(options) {
      const given = options instanceof InternalSecureContext ? options : options?.secureContext;
      const next = {};
      if (!given && options) {
        // An empty version is none, here.
        options = { ...options };
        for (const name of ['minVersion', 'maxVersion', 'secureProtocol']) if (options[name] != null && !options[name]) options[name] = undefined;
        validateSecureContextOptions(options);
        const read = processPfxOptions(readFileOptions(options));
        for (const name of serverContextOptions) next[name] = read[name];
        for (const name of ['cert', 'key', 'ca', 'crl']) {
          next[name] ||= undefined;
          if (next[name]) validatePem(`options.${name}`, next[name]);
        }
        next.ca ??= defaultAuthorities;
        if (read._pfxExtraCACerts) next.ca = [...listOf(next.ca), ...read._pfxExtraCACerts];
        next.allowPartialTrustChain = Boolean(read.allowPartialTrustChain);
        if (next.servername) validateString(next.servername, 'options.servername');
        if (next.secureOptions && typeof next.secureOptions !== 'number') throw wrongType('options.secureOptions', 'number', next.secureOptions);
        next.secureOptions ||= 0;
        if (read.honorCipherOrder !== false) next.secureOptions |= CIPHER_SERVER_PREFERENCE;
        validateCiphers(next.ciphers);
        this._contextOptions = next;
      }
      this._sharedCreds = given ?? new InternalSecureContext({
        ...next, requestCert: this._requestCert, rejectUnauthorized: this._rejectUnauthorized, ticketKeys: this._ticketKeys,
      });
      Object.assign(this, next);
    },
    getTicketKeys() { return Buffer.from(this._ticketKeys); },
    setTicketKeys(keys) {
      if (!ArrayBuffer.isView(keys)) throw wrongType('buffer', bufferTypes, keys);
      if (keys.byteLength !== 48) throw codedError(Error, 'ERR_INTERNAL_ASSERTION', 'Session ticket keys must be a 48-byte buffer');
      this._ticketKeys = Buffer.from(viewOf(keys));
      if (this._contextOptions) this.setSecureContext(this._contextOptions);
    },
  };

  function Server(options, listener) {
    if (!new.target && !(this instanceof Server)) return new Server(options, listener);
    if (typeof options === 'function') [options, listener] = [{}, options];
    else if (options != null && typeof options !== 'object') throw wrongType('options', 'object', options);
    options ??= {};
    const { signal: _signal, ...plain } = options instanceof InternalSecureContext ? {} : options;
    const server = new.target ? Reflect.construct(NetServer, [plain], new.target) : NetServer.call(this, plain) ?? this;
    initServer(server, options);
    if (listener) server.on('secureConnection', listener);
    return server;
  }
  Server.prototype = Object.create(NetServer.prototype, { constructor: { value: Server, writable: true, configurable: true } });
  Object.setPrototypeOf(Server, NetServer);
  const kRejection = Symbol.for('nodejs.rejection');
  /** What an async listener of 'secureConnection' throws is its socket's. */
  function rejected(Base) {
    return function (error, event, ...args) {
      if (event === 'secureConnection') args[0].destroy(error);
      else Base.prototype[kRejection].call(this, error, event, ...args);
    };
  }
  Object.defineProperty(Server.prototype, kRejection, { value: rejected(NetServer), writable: true, configurable: true });
  for (const [name, value] of Object.entries(serverMethods)) Object.defineProperty(Server.prototype, name, { value, writable: true, configurable: true, enumerable: true });
  function createServer(options, listener) { return new Server(options, listener); }

  /** Makes a server of another protocol one over TLS: it hears of its sockets by 'secureConnection'. */
  function secure(server, options) {
    for (const [name, value] of Object.entries(serverMethods)) Object.defineProperty(server, name, { value, writable: true, configurable: true, enumerable: false });
    initServer(server, options);
    return server;
  }

  /** The server's end of a connection that Bun.serve gives away: `id` is the number of its session, and `carrier` its socket. */
  function adopt(id, carrier) { return new TLSSocket(carrier, { isServer: true, [kAdopted]: id }); }

  /** What `accept` needs for the `tls` of a Bun.listen. */
  const readListener = tls => readTlsOptions(tls, true);
  /** The server's end of a connection to a Bun.listen, which says 'secure' once it is one. */
  function accept(listener, carrier) {
    const { context, requestCert, rejectUnauthorized, alpn } = listener;
    return new TLSSocket(carrier, { isServer: true, secureContext: { context }, requestCert, rejectUnauthorized, ALPNProtocols: alpn });
  }

  /** Two streams of one session: what is written to `cleartext` can be read from `encrypted`, and the other way round. */
  class SecurePair extends EventEmitter {
    constructor(secureContext = createSecureContext(), isServer = false, requestCert = !isServer, rejectUnauthorized = false, options = {}) {
      super();
      const [encrypted, carrier] = builtins.stream.duplexPair();
      this.server = options.server;
      this.credentials = secureContext;
      this.encrypted = encrypted;
      this.cleartext = new TLSSocket(carrier, { secureContext, isServer, requestCert, rejectUnauthorized, ...options });
      this.cleartext.once('secure', () => this.emit('secure'));
    }

    destroy() {
      this.cleartext.destroy();
      this.encrypted.destroy();
    }
  }

  function createSecurePair(...args) { return new SecurePair(...args); }

  // node:tls

  const tls = {
    CLIENT_RENEG_LIMIT: 3,
    CLIENT_RENEG_WINDOW: 600,
    connect: connectTls,
    convertALPNProtocols,
    createSecureContext,
    createSecurePair,
    createServer,
    get DEFAULT_CIPHERS() { return allDefaultCiphers(); },
    set DEFAULT_CIPHERS(value) {
      if (value) {
        validateCiphers(value, 'value');
        const next = stripTls13Ciphers(value);
        value = next.ciphers;
        contextFor({ ciphers: value }, true);
        assignedCiphers = next;
      } else assignedCiphers = undefined;
      defaultCiphers = value;
    },
    get DEFAULT_ECDH_CURVE() { return defaultCurve; },
    set DEFAULT_ECDH_CURVE(value) { defaultCurve = value; },
    get DEFAULT_MAX_VERSION() { return defaultMaxVersion; },
    set DEFAULT_MAX_VERSION(value) { defaultMaxVersion = value; },
    get DEFAULT_MIN_VERSION() { return defaultMinVersion; },
    set DEFAULT_MIN_VERSION(value) { defaultMinVersion = value; },
    getCiphers,
    getCertificateCompressionAlgorithms() { return []; },
    setDefaultCACertificates,
    parseCertString,
    SecureContext,
    Server,
    TLSSocket,
    checkServerIdentity,
    get rootCertificates() { return bundledCertificates(); },
    getCACertificates,
  };
  Object.defineProperty(connectTls, 'name', { value: 'connect', configurable: true });
  Object.defineProperty(tls, 'rootCertificates', { configurable: false });
  // For node:http2, Bun.listen and Bun.serve.
  Object.defineProperty(tls, Symbol.for('home.tls.internals'), { value: { secure, adopt, accept, readListener, serveOptions } });
  globalThis.__home_ssl_ctx_live_count = () => liveContexts;

  /** `C=US\nO=Example` as an object, with a list for what is there more than once. */
  function parseCertString(text) {
    const lines = typeof text === 'string' ? text.split('\n') : [];
    const pairs = lines.filter(line => line.indexOf('=') > 0).map(line => [line.slice(0, line.indexOf('=')), line.slice(line.indexOf('=') + 1)]);
    return grouped(pairs, { __proto__: null }, true);
  }

  /** `infoAccess` as text becomes lists by key. */
  function translatePeerCertificate(cert) {
    if (!cert) return null;
    if (typeof cert !== 'object') return cert;
    if (cert.issuerCertificate != null && cert.issuerCertificate !== cert) cert.issuerCertificate = translatePeerCertificate(cert.issuerCertificate);
    if (typeof cert.infoAccess !== 'string') return cert;
    const lines = [...cert.infoAccess.matchAll(/([^\n:]*):([^\n]*)(?:\n|$)/g)];
    cert.infoAccess = grouped(lines.map(([, key, value]) => [key, value.startsWith('"') ? JSON.parse(value) : value]), { __proto__: null }, false);
    return cert;
  }

  // node:https

  function makeHttps(http) {
    const HttpAgent = http.Agent;

    function Agent(options) {
      const opts = { __proto__: null, defaultPort: 443, protocol: 'https:', ...options };
      const agent = Reflect.construct(HttpAgent, [opts], new.target || Agent);
      const cached = opts.maxCachedSessions;
      if (cached !== undefined) {
        if (typeof cached !== 'number') throw wrongType('options.maxCachedSessions', 'number', cached);
        if (Number.isNaN(cached) || cached < 0) throw outOfRange('options.maxCachedSessions', '>= 0', cached);
      }
      agent.options = opts;
      agent.defaultPort = opts.defaultPort;
      agent.protocol = opts.protocol;
      agent.maxCachedSessions = cached ?? 100;
      agent._sessionCache = { map: {}, list: [] };
      return agent;
    }
    Agent.prototype = Object.create(HttpAgent.prototype, { constructor: { value: Agent, writable: true, configurable: true } });
    Object.setPrototypeOf(Agent, HttpAgent);

    const text = value => (value == null ? '' : Array.isArray(value) ? value.map(item => (Buffer.isBuffer(item) ? item.toString() : isPemObject(item) ? text(item.pem) : String(item))).join(',') : Buffer.isBuffer(value) ? value.toString() : String(value));
    /** All that decides whether two requests may share a connection. */
    Agent.prototype.getName = function getName(options = {}) {
      const names = [
        'ca', 'cert', 'clientCertEngine', 'ciphers', 'key', 'pfx', 'rejectUnauthorized', 'servername', 'minVersion', 'maxVersion', 'secureProtocol', 'crl',
        'honorCipherOrder', 'ecdhCurve', 'dhparam', 'secureOptions', 'sessionIdContext',
      ];
      const o = options || {};
      const { port, sigalgs } = o;
      const parts = [`${o.host || 'localhost'}:${port ?? ''}:${o.localAddress || ''}`, ...names.map(name => text(o[name])), sigalgs === undefined ? '' : JSON.stringify(sigalgs), text(o.privateKeyIdentifier), text(o.privateKeyEngine)];
      return parts.join(':');
    };
    Agent.prototype._getSession = function _getSession(key) { return this._sessionCache.map[key]; };
    Agent.prototype._cacheSession = function _cacheSession(key, session) {
      if (this.maxCachedSessions === 0) return;
      const { map, list } = this._sessionCache;
      if (map[key]) {
        map[key] = session;
        return;
      }
      if (list.length >= this.maxCachedSessions) this._evictSession(list[0]);
      list.push(key);
      map[key] = session;
    };
    Agent.prototype._evictSession = function _evictSession(key) {
      const { map, list } = this._sessionCache;
      const at = list.indexOf(key);
      if (at < 0) return;
      list.splice(at, 1);
      delete map[key];
    };
    Agent.prototype.createConnection = function createConnection(...args) {
      const { opts, cb } = normalizeConnectArgs(args);
      const options = { ...this.options, ...opts };
      const key = options._agentKey ?? this.getName(options);
      const session = this._getSession(key);
      if (session) options.session ??= session;
      const socket = connectTls(options);
      if (cb) socket.once('secureConnect', cb);
      socket.on('session', value => this._cacheSession(key, value));
      socket.once('close', hadError => { if (hadError) this._evictSession(key); });
      return socket;
    };
    const globalAgent = new Agent({ keepAlive: true, scheduling: 'lifo', timeout: 5000 });

    function HttpsServer(options, listener) {
      if (!new.target && !(this instanceof HttpsServer)) return new HttpsServer(options, listener);
      if (typeof options === 'function') [options, listener] = [{}, options];
      else if (options != null && (typeof options !== 'object' || Array.isArray(options))) throw wrongType('options', 'object', options);
      options = { ...options };
      if (!options.ALPNProtocols && typeof options.ALPNCallback !== 'function') options.ALPNProtocols = ['http/1.1'];
      if (typeof options.ALPNCallback !== 'function') options.ALPNCallback = undefined;
      const server = http.createServer(options, listener);
      Object.setPrototypeOf(server, (new.target ?? HttpsServer).prototype);
      server._isHttpsServer = true;
      // Requests come over what TLS gives, and not over what it runs on.
      server.removeAllListeners('connection');
      initServer(server, options);
      server.on('secureConnection', socket => server._handleConnection(socket));
      server.on('tlsClientError', (error, socket) => { if (!server.emit('clientError', error, socket)) socket.destroy(error); });
      return server;
    }
    HttpsServer.prototype = Object.create(http.Server.prototype, { constructor: { value: HttpsServer, writable: true, configurable: true } });
    Object.setPrototypeOf(HttpsServer, http.Server);
    Object.defineProperty(HttpsServer.prototype, kRejection, { value: rejected(http.Server), writable: true, configurable: true });
    for (const [name, value] of Object.entries(serverMethods)) Object.defineProperty(HttpsServer.prototype, name, { value, writable: true, configurable: true, enumerable: true });

    function normalizeHttpsReqArgs(urlOrOpts, opts, cb) {
      let reqOpts;
      let callback = cb;
      if (typeof urlOrOpts === 'string' || urlOrOpts instanceof URL) {
        let u;
        if (typeof urlOrOpts === 'string') {
          try {
            u = new URL(urlOrOpts);
          } catch {
            throw nodeErr('ERR_INVALID_URL', 'Invalid URL', TypeError);
          }
          if ((u.protocol === 'http:' || u.protocol === 'https:') && !u.hostname) {
            throw nodeErr('ERR_INVALID_URL', 'Invalid URL', TypeError);
          }
        } else {
          u = urlOrOpts;
        }
        if (typeof opts === 'function') { callback = opts; opts = {}; }
        let auth;
        if (u.username || u.password) {
          let user = u.username || '';
          let pass = u.password || '';
          try { user = decodeURIComponent(user); } catch {}
          try { pass = decodeURIComponent(pass); } catch {}
          auth = `${user}:${pass}`;
        }
        const extraFromUrl = urlOrOpts instanceof URL ? Object.assign({}, urlOrOpts) : {};
        reqOpts = Object.assign(extraFromUrl, {
          protocol: u.protocol || 'https:',
          hostname: u.hostname,
          port: u.port ? Number(u.port) : undefined,
          path: (u.pathname || '/') + (u.search || ''),
          ...(auth !== undefined ? { auth } : {}),
        }, opts || {});
      } else {
        if (typeof opts === 'function') { callback = opts; }
        reqOpts = Object.assign({}, urlOrOpts || {});
        if (!reqOpts.protocol) reqOpts.protocol = 'https:';
      }
      if (reqOpts.servername === undefined && reqOpts.headers && typeof reqOpts.headers === 'object' && !Array.isArray(reqOpts.headers)) {
        for (const hk of Object.keys(reqOpts.headers)) {
          if (hk.toLowerCase() === 'host' && typeof reqOpts.headers[hk] === 'string' && reqOpts.headers[hk]) {
            reqOpts.servername = reqOpts.headers[hk].replace(/:\d+$/, '');
            break;
          }
        }
      }
      if (reqOpts.agent === undefined && !reqOpts.createConnection) {
        reqOpts.agent = https.globalAgent;
      } else if (reqOpts.agent === false && !reqOpts.createConnection) {
        reqOpts.createConnection = connOpts => connectTls(connOpts);
      }
      reqOpts._defaultProtocol = 'https:';
      return { reqOpts, callback };
    }
    function httpsRequest(urlOrOpts, opts, cb) {
      const { reqOpts, callback } = normalizeHttpsReqArgs(urlOrOpts, opts, cb);
      return http.request(reqOpts, callback);
    }
    function httpsGet(urlOrOpts, opts, cb) {
      const req = httpsRequest(urlOrOpts, opts, cb);
      req.end();
      return req;
    }

    const https = {
      ...http,
      Agent,
      globalAgent,
      Server: HttpsServer,
      createServer: (options, listener) => new HttpsServer(options, listener),
      request: httpsRequest,
      get: httpsGet,
    };
    return https;
  }

  const https = builtins.http ? makeHttps(builtins.http) : undefined;
  const common = { SecureContext, createSecureContext, translatePeerCertificate };
  const wrap = { TLSSocket, Server, createServer, connect: connectTls };
  return { tls, 'node:tls': tls, _tls_common: common, 'node:_tls_common': common, _tls_wrap: wrap, 'node:_tls_wrap': wrap, https, 'node:https': https };
};
