// `node:tls` and `node:https` over the native TLS client (tool_tls.zig).
//
// A TLSSocket is a net.Socket whose descriptor is swapped after connecting: the
// native side takes over the connection and hands back one that carries the
// same conversation in the clear. Nothing is written before the handshake
// ended and the certificate was accepted. Servers cannot encrypt yet, so they
// refuse to listen instead of answering in plain text.
globalThis.__home_tool_install_tls = function(builtins) {
  'use strict';
  const internals = globalThis.__home_tool_net_internals;
  delete globalThis.__home_tool_net_internals;
  if (!internals || typeof internals.native.tlsConnect !== 'function') return;
  const { native, detach } = internals;
  const net = builtins.net;
  const { Duplex } = builtins.stream;
  const Buffer = globalThis.Buffer;
  const env = globalThis.process.env;
  const TLS_VERSION_RANK = { 'TLSv1': 1, 'TLSv1.1': 2, 'TLSv1.2': 3, 'TLSv1.3': 4 };

  function nodeErr(code, message, Ctor = Error) {
    const error = new Ctor(message);
    error.code = code;
    return error;
  }
  const notImplemented = what => nodeErr('ERR_METHOD_NOT_IMPLEMENTED', `${what} is not implemented in Home yet`);

  function parseAlpnProtocols(input) {
    if (input === undefined || input === null) return [];
    if (Array.isArray(input)) {
      const out = [];
      for (const item of input) {
        if (typeof item === 'string') { if (item.length > 0) out.push(item); }
        else if (Buffer.isBuffer(item) || ArrayBuffer.isView(item)) {
          const b = Buffer.from(item.buffer, item.byteOffset, item.byteLength);
          if (b.length > 0) out.push(b.toString('utf8'));
        }
      }
      return out;
    }
    if (Buffer.isBuffer(input) || ArrayBuffer.isView(input)) {
      const b = Buffer.from(input.buffer, input.byteOffset, input.byteLength);
      const out = [];
      let i = 0;
      while (i < b.length) {
        const len = b[i++];
        if (len === 0 || i + len > b.length) break;
        out.push(b.subarray(i, i + len).toString('utf8'));
        i += len;
      }
      return out;
    }
    throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "ALPNProtocols" option must be an Array, TypedArray, or DataView.', TypeError);
  }

  function clonePemList(val, fieldName) {
    if (val === undefined || val === null) return [];
    const arr = Array.isArray(val) ? val : [val];
    const out = [];
    for (const item of arr) {
      if (typeof item === 'string') {
        if (item.trim().length > 0 && !item.includes('-----BEGIN ')) {
          throw nodeErr('ERR_OSSL_PEM_NO_START_LINE', `Invalid PEM format for ${fieldName}`);
        }
        out.push(Buffer.from(item, 'utf8'));
      } else if (Buffer.isBuffer(item) || ArrayBuffer.isView(item)) {
        const copy = Buffer.allocUnsafe(item.byteLength);
        copy.set(new Uint8Array(item.buffer, item.byteOffset, item.byteLength));
        out.push(copy);
      } else if (item && typeof item === 'object' && item.pem) {
        out.push(Buffer.from(String(item.pem), 'utf8'));
      } else {
        throw nodeErr('ERR_INVALID_ARG_TYPE', `The "${fieldName}" option must be a string, Buffer, or Array.`, TypeError);
      }
    }
    return out;
  }

  class SecureContext {
    constructor(opts = {}) {
      if (opts !== undefined && (typeof opts !== 'object' || opts === null)) {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "options" argument must be of type object.', TypeError);
      }
      const minVersion = opts.minVersion || 'TLSv1.2';
      const maxVersion = opts.maxVersion || 'TLSv1.3';
      if (!(minVersion in TLS_VERSION_RANK)) {
        throw nodeErr('ERR_TLS_INVALID_PROTOCOL_VERSION', `Invalid minVersion: ${minVersion}`, TypeError);
      }
      if (!(maxVersion in TLS_VERSION_RANK)) {
        throw nodeErr('ERR_TLS_INVALID_PROTOCOL_VERSION', `Invalid maxVersion: ${maxVersion}`, TypeError);
      }
      if (TLS_VERSION_RANK[minVersion] > TLS_VERSION_RANK[maxVersion]) {
        throw nodeErr('ERR_TLS_INVALID_PROTOCOL_VERSION', `minVersion (${minVersion}) cannot be greater than maxVersion (${maxVersion})`, TypeError);
      }
      this.minVersion = minVersion;
      this.maxVersion = maxVersion;
      this.ca = clonePemList(opts.ca, 'ca');
      this.cert = clonePemList(opts.cert, 'cert');
      this.key = clonePemList(opts.key, 'key');
      this.ciphers = opts.ciphers ? String(opts.ciphers) : 'TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256:TLS_AES_128_GCM_SHA256';
      this.alpnProtocols = parseAlpnProtocols(opts.ALPNProtocols);
      this.context = this;
    }
  }

  function createSecureContext(opts = {}) {
    return new SecureContext(opts);
  }

  // What OpenSSL calls the reasons not to trust a certificate.
  const VERIFY_ERRORS = {
    CertificateExpired: ['CERT_HAS_EXPIRED', 'certificate has expired'],
    CertificateNotYetValid: ['CERT_NOT_YET_VALID', 'certificate is not yet valid'],
    CertificateIssuerMismatch: ['UNABLE_TO_GET_ISSUER_CERT_LOCALLY', 'unable to get local issuer certificate'],
    CertificateSignatureInvalid: ['CERT_SIGNATURE_FAILURE', 'certificate signature failure'],
    InvalidSignature: ['CERT_SIGNATURE_FAILURE', 'certificate signature failure'],
    SignatureVerificationFailed: ['CERT_SIGNATURE_FAILURE', 'certificate signature failure'],
  };
  const CONNECTION_ERRORS = {
    ConnectionResetByPeer: ['ECONNRESET', 'read ECONNRESET'],
    BrokenPipe: ['EPIPE', 'write EPIPE'],
    ConnectionTimedOut: ['ETIMEDOUT', 'read ETIMEDOUT'],
    TlsConnectionTruncated: ['ECONNRESET', 'Client network socket disconnected before secure TLS connection was established'],
  };

  function verifyError(name, chain) {
    if (name !== 'TlsCertificateNotVerified') {
      const known = VERIFY_ERRORS[name];
      return known && nodeErr(known[0], known[1]);
    }
    const last = chain[chain.length - 1];
    const isSelfSigned = last !== undefined && last.subject === last.issuer;
    if (isSelfSigned && chain.length === 1) return nodeErr('DEPTH_ZERO_SELF_SIGNED_CERT', 'self-signed certificate');
    if (isSelfSigned) return nodeErr('SELF_SIGNED_CERT_IN_CHAIN', 'self-signed certificate in certificate chain');
    if (chain.length < 2) return nodeErr('UNABLE_TO_VERIFY_LEAF_SIGNATURE', 'unable to verify the first certificate');
    return nodeErr('UNABLE_TO_GET_ISSUER_CERT_LOCALLY', 'unable to get local issuer certificate');
  }

  function sessionError(name, alert) {
    const connection = CONNECTION_ERRORS[name];
    if (connection) return Object.assign(nodeErr(connection[0], connection[1]), { syscall: connection[1].split(' ')[0] });
    if (alert) return nodeErr(`ERR_SSL_TLSV1_ALERT_${alert.toUpperCase()}`, `tlsv1 alert ${alert.replace(/_/g, ' ')}`);
    const words = String(name).replace(/([a-z0-9])([A-Z])/g, '$1_$2');
    return nodeErr(`ERR_SSL_${words.toUpperCase()}`, words.replace(/_/g, ' ').toLowerCase());
  }

  function unfqdn(host) { return String(host).replace(/[.]$/, ''); }

  // Port of Node's lib/tls.js.
  function checkServerIdentity(hostname, cert) {
    const { subject } = cert;
    const altNames = cert.subjectaltname;
    const dnsNames = [];
    const ips = [];
    hostname = `${hostname}`;
    if (altNames) {
      for (const name of altNames.split(', ')) {
        if (name.startsWith('DNS:')) dnsNames.push(name.slice(4));
        else if (name.startsWith('IP Address:')) ips.push(canonicalIp(name.slice(11)));
      }
    }
    let valid = false;
    let reason = 'Unknown reason';
    hostname = unfqdn(hostname);
    if (net.isIP(hostname)) {
      valid = ips.includes(canonicalIp(hostname));
      if (!valid) reason = `IP: ${hostname} is not in the cert's list: ${ips.join(', ')}`;
    }
    else if (dnsNames.length > 0 || (subject && subject.CN)) {
      const hostParts = splitHost(hostname);
      const wildcard = pattern => check(hostParts, pattern, true);
      if (dnsNames.length > 0) {
        valid = dnsNames.some(wildcard);
        if (!valid) reason = `Host: ${hostname}. is not in the cert's altnames: ${altNames}`;
      }
      else {
        const cn = subject.CN;
        valid = Array.isArray(cn) ? cn.some(wildcard) : wildcard(cn);
        if (!valid) reason = `Host: ${hostname}. is not cert's CN: ${cn}`;
      }
    }
    else reason = 'Cert does not contain a DNS name';
    if (valid) return undefined;
    const error = nodeErr('ERR_TLS_CERT_ALTNAME_INVALID', `Hostname/IP does not match certificate's altnames: ${reason}`);
    return Object.assign(error, { reason, host: hostname, cert });
  }

  function canonicalIp(address) {
    if (net.isIP(address) !== 6) return address;
    return new URL(`http://[${address}]/`).hostname;
  }
  function splitHost(host) { return unfqdn(host).toLowerCase().split('.'); }

  function check(hostParts, pattern, wildcards) {
    if (!pattern) return false;
    const patternParts = splitHost(pattern);
    if (hostParts.length !== patternParts.length || patternParts.includes('')) return false;
    if (patternParts.some(part => /[^\u0021-\u007F]/u.test(part))) return false;
    for (let i = hostParts.length - 1; i > 0; i -= 1) if (hostParts[i] !== patternParts[i]) return false;
    const [hostSubdomain] = hostParts;
    const [patternSubdomain] = patternParts;
    const parts = patternSubdomain.split('*', 3);
    if (parts.length === 1 || patternSubdomain.includes('xn--')) return hostSubdomain === patternSubdomain;
    if (!wildcards || parts.length > 2 || patternParts.length <= 2) return false;
    const [prefix, suffix] = parts;
    return prefix.length + suffix.length <= hostSubdomain.length && hostSubdomain.startsWith(prefix) && hostSubdomain.endsWith(suffix);
  }

  function names(attributes) {
    const object = Object.create(null);
    for (const [name, values] of Object.entries(attributes)) object[name] = values.length === 1 ? values[0] : values;
    return object;
  }

  // The object that getPeerCertificate() returns.
  function legacyCertificate(certificate) {
    const legacy = {
      subject: names(certificate._subjectAttrs),
      issuer: names(certificate._issuerAttrs),
      subjectaltname: certificate.subjectAltName,
      infoAccess: undefined,
      ca: certificate.ca,
    };
    if (certificate.infoAccess) {
      legacy.infoAccess = Object.create(null);
      for (const line of certificate.infoAccess.trimEnd().split('\n')) {
        const at = line.indexOf(':');
        (legacy.infoAccess[line.slice(0, at)] ??= []).push(line.slice(at + 1));
      }
    }
    const key = certificate.publicKey;
    if (key && key.asymmetricKeyType === 'rsa') {
      const { n, e } = key.export({ format: 'jwk' });
      const modulus = Buffer.from(n, 'base64url');
      legacy.modulus = modulus.toString('hex').toUpperCase();
      legacy.bits = modulus.length * 8 - Math.clz32(modulus[0]) + 24;
      legacy.exponent = `0x${BigInt(`0x${Buffer.from(e, 'base64url').toString('hex')}`).toString(16)}`;
      legacy.pubkey = key.export({ format: 'der', type: 'spki' });
    }
    return Object.assign(legacy, {
      valid_from: certificate.validFrom,
      valid_to: certificate.validTo,
      fingerprint: certificate.fingerprint,
      fingerprint256: certificate.fingerprint256,
      fingerprint512: certificate.fingerprint512,
      ext_key_usage: certificate.keyUsage,
      serialNumber: certificate.serialNumber,
      raw: certificate.raw,
    });
  }

  function cipherOf(name, version) {
    const standardName = `TLS_${name}`;
    if (version === 'TLSv1.3') return { name: standardName, standardName, version };
    const short = name.replace('_WITH_', '_').replace(/AES_(\d+)/, 'AES$1').replace('POLY1305_SHA256', 'POLY1305');
    return { name: short.replace(/_/g, '-'), standardName, version: 'TLSv1.2' };
  }

  // One string of PEM blocks, or null.
  const pemText = list => list.length === 0 ? null : list.map(item => item.toString('latin1')).join('\n');

  let extraCa;
  function extraCertificates() {
    if (extraCa === undefined) {
      extraCa = null;
      const path = env.NODE_EXTRA_CA_CERTS;
      if (path) {
        try { extraCa = builtins.fs.readFileSync(path, 'latin1'); }
        catch (error) { globalThis.process.emitWarning(`Ignoring extra certs from \`${path}\`, load failed: ${error.message}`); }
      }
    }
    return extraCa;
  }

  // A connected net.Socket that carries `stream`, for streams without a descriptor.
  function socketOver(stream) {
    const pair = native.unixSocketPair();
    if (typeof pair.fd0 !== 'number') throw nodeErr(pair.error || 'EMFILE', 'socketpair failed');
    const near = new net.Socket({ fd: pair.fd0, allowHalfOpen: true });
    stream.on('data', chunk => near.write(chunk));
    stream.on('end', () => near.end());
    stream.on('error', error => near.destroy(error));
    stream.on('close', () => near.destroy());
    near.on('data', chunk => stream.write(chunk));
    near.on('end', () => stream.end());
    near.on('error', () => stream.destroy());
    return new net.Socket({ fd: pair.fd1, allowHalfOpen: true });
  }

  class TLSSocket extends net.Socket {
    constructor(socket, options = {}) {
      if (options.isServer) throw notImplemented('The server side of TLS');
      super({ allowHalfOpen: options.allowHalfOpen, signal: options.signal });
      this.encrypted = true;
      this.authorized = false;
      this.authorizationError = null;
      this.alpnProtocol = null;
      this.servername = null;
      this.secureConnecting = true;
      this._tlsOptions = options;
      this._context = options.secureContext instanceof SecureContext ? options.secureContext : createSecureContext(options);
      this._session = 0;
      this._result = null;
      this._chain = [];
      this._parent = null;
      if (socket) this._adopt(socket);
    }

    // Nothing is written before the peer is known to be the right one.
    get _held() { return this.connecting || this.secureConnecting; }

    _adopt(socket) {
      if (!(socket instanceof Duplex) && typeof socket.write !== 'function') {
        throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "socket" argument must be an instance of Duplex.', TypeError);
      }
      const parent = this._parent = socket instanceof net.Socket ? socket : socketOver(socket);
      this.connecting = Boolean(parent.connecting);
      parent.on('error', error => this.destroy(error));
      parent.on('close', () => this.destroy());
      const take = () => {
        if (this.destroyed) return;
        this.connecting = false;
        if (parent.destroyed || !(parent._fd >= 0)) {
          this.destroy(sessionError('TlsConnectionTruncated'));
          return;
        }
        for (const name of ['localAddress', 'localPort', 'localFamily', 'remoteAddress', 'remotePort', 'remoteFamily']) this[name] = parent[name];
        this._handshake(detach(parent));
      };
      if (parent.connecting) parent.once('connect', take);
      // The caller first gets to add its listeners.
      else globalThis.process.nextTick(take);
    }

    _onConnected() {
      super._onConnected();
      if (!this.destroyed) this._handshake(detach(this));
    }

    _handshake(fd) {
      const options = this._tlsOptions;
      const context = this._context;
      const host = options.servername || options.host || (options.socket && options.socket._host) || 'localhost';
      const name = this._hostname = unfqdn(host);
      this._rejects = options.rejectUnauthorized !== undefined ? options.rejectUnauthorized !== false : env.NODE_TLS_REJECT_UNAUTHORIZED !== '0';
      const custom = typeof options.checkServerIdentity === 'function' && options.checkServerIdentity !== checkServerIdentity;
      const alpn = parseAlpnProtocols(options.ALPNProtocols).map((protocol) => {
        const bytes = Buffer.from(protocol).toString('latin1');
        return String.fromCharCode(bytes.length) + bytes;
      }).join('');
      const started = native.tlsConnect(fd, net.isIP(name) ? '' : name, custom ? '' : name, alpn, pemText(context.ca), context.ca.length > 0 ? null : extraCertificates(), this._rejects);
      if (started === null) {
        native.close(fd);
        this.destroy(nodeErr('ERR_TLS_HANDSHAKE_FAILED', 'Could not start the TLS handshake'));
        return;
      }
      this._session = started[1];
      this._attachFd(started[0], {});
    }

    _handlePoll(mask) {
      if (this._session !== 0 && this.secureConnecting && !this.destroyed) {
        const announced = native.read(this._fd, 1);
        if (announced === null) return;
        const error = this._handshakeEnded();
        if (error) {
          this.destroy(error);
          return;
        }
        this.secureConnecting = false;
        this.emit('secureConnect');
        this.emit('secure');
        if (this.destroyed) return;
        this._flushWrites();
      }
      super._handlePoll(mask);
    }

    // Returns why the connection cannot be used.
    _handshakeEnded() {
      const result = this._result = JSON.parse(native.tlsResult(this._session));
      const { X509Certificate } = builtins.crypto;
      this._chain = result.chain.map(der => new X509Certificate(Buffer.from(der, 'base64')));
      const options = this._tlsOptions;
      const context = this._context;
      const isMismatch = name => name === 'CertificateHostMismatch';
      const mismatch = () => checkServerIdentity(this._hostname, this.getPeerCertificate())
        || nodeErr('ERR_TLS_CERT_ALTNAME_INVALID', `Hostname/IP does not match certificate's altnames: Host: ${this._hostname}.`);
      if (result.failure !== null) {
        if (isMismatch(result.failure)) return mismatch();
        return verifyError(result.failure, this._chain) || sessionError(result.failure, result.alert);
      }
      const rank = TLS_VERSION_RANK[result.version];
      if (rank < TLS_VERSION_RANK[context.minVersion] || rank > TLS_VERSION_RANK[context.maxVersion]) {
        return nodeErr('ERR_SSL_UNSUPPORTED_PROTOCOL', 'unsupported protocol');
      }
      if (result.certificateRequested && context.cert.length > 0) return notImplemented('Authenticating with a client certificate');
      let error;
      if (result.unauthorized !== null) {
        error = isMismatch(result.unauthorized) ? mismatch() : verifyError(result.unauthorized, this._chain) || sessionError(result.unauthorized);
      }
      else if (typeof options.checkServerIdentity === 'function') {
        error = options.checkServerIdentity(this._hostname, this.getPeerCertificate(true));
      }
      if (error && this._rejects) return error;
      this.authorized = !error;
      this.authorizationError = error ? error.code || error.message : null;
      this.alpnProtocol = result.alpn || false;
      this.servername = false;
      return undefined;
    }

    _endError() {
      const failure = this._session === 0 ? null : native.tlsFailure(this._session);
      return failure === null ? null : sessionError(failure);
    }

    _closeNative(hadError) {
      if (this._destroyed) return;
      super._closeNative(hadError);
      if (this._session !== 0) native.tlsRelease(this._session);
      this._session = 0;
      if (this._parent && !this._parent.destroyed) this._parent.destroy();
    }

    getProtocol() { return this._result && !this.destroyed ? this._result.version : null; }
    getCipher() { return this._result && this._result.cipher ? cipherOf(this._result.cipher, this._result.version) : undefined; }
    getPeerX509Certificate() { return this._chain[0]; }
    getPeerCertificate(detailed) {
      if (this._chain.length === 0) return {};
      const list = this._chain.map(legacyCertificate);
      if (detailed) {
        list.forEach((certificate, index) => {
          if (index + 1 < list.length) certificate.issuerCertificate = list[index + 1];
          else if (this._chain[index].subject === this._chain[index].issuer) certificate.issuerCertificate = certificate;
        });
      }
      return list[0];
    }
    getCertificate() { return {}; }
    getX509Certificate() { return undefined; }
    isSessionReused() { return false; }
    getSession() { return undefined; }
    getTLSTicket() { return undefined; }
    disableRenegotiation() {}
    setServername(name) {
      if (typeof name !== 'string') throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "name" argument must be of type string.', TypeError);
      this._tlsOptions = { ...this._tlsOptions, servername: name };
    }
    renegotiate(_options, callback) {
      const error = notImplemented('TLS renegotiation');
      if (typeof callback === 'function') globalThis.process.nextTick(callback, error);
      return false;
    }
    exportKeyingMaterial() { throw notImplemented('tlsSocket.exportKeyingMaterial()'); }
  }

  // connect(options), connect(path), connect(port, host), each with (options, callback).
  function connect(...args) {
    let options = {};
    const callback = typeof args[args.length - 1] === 'function' ? args.pop() : undefined;
    if (args[0] !== null && typeof args[0] === 'object') options = { ...args[0] };
    else {
      if (typeof args[0] === 'string' && !(Number(args[0]) >= 0)) options.path = args[0];
      else options.port = args[0];
      if (typeof args[1] === 'string') options.host = args[1];
      const last = args[args.length - 1];
      if (args.length > 1 && last !== null && typeof last === 'object') Object.assign(options, last);
    }
    if (options.servername && net.isIP(options.servername)) {
      globalThis.process.emitWarning('Setting the TLS ServerName to an IP address is not permitted by RFC 6066. This will be ignored in a future version.', 'DeprecationWarning', 'DEP0123');
    }
    const socket = new TLSSocket(options.socket, options);
    if (callback) socket.once('secureConnect', callback);
    if (!options.socket) {
      if (options.timeout) socket.setTimeout(options.timeout);
      socket.connect(options);
    }
    return socket;
  }

  // Configured like Node's, up to the point where it would have to encrypt.
  const refuse = (server, what) => {
    server.listen = function() { throw notImplemented(what); };
    return server;
  };
  class TLSServer extends net.Server {
    constructor(options, listener) {
      if (typeof options === 'function') { listener = options; options = {}; }
      super(options || {});
      this.setSecureContext(options || {});
      if (typeof listener === 'function') this.on('secureConnection', listener);
      refuse(this, 'tls.Server');
    }
    setSecureContext(options) {
      this.secureContext = options.secureContext instanceof SecureContext ? options.secureContext : createSecureContext(options);
      if (options.ALPNProtocols !== undefined) this.ALPNProtocols = parseAlpnProtocols(options.ALPNProtocols);
    }
  }
  function Server(options, listener) { return Reflect.construct(TLSServer, [options, listener], new.target || Server); }
  Server.prototype = TLSServer.prototype;
  Object.setPrototypeOf(Server, TLSServer);

  const tls = {
    TLSSocket,
    Server,
    SecureContext,
    createSecureContext,
    checkServerIdentity,
    connect,
    createServer: (options, listener) => new TLSServer(options, listener),
    getCiphers: () => ['tls_aes_128_gcm_sha256', 'tls_aes_256_gcm_sha384', 'tls_chacha20_poly1305_sha256', 'ecdhe-rsa-aes128-gcm-sha256', 'ecdhe-rsa-aes256-gcm-sha384', 'ecdhe-rsa-chacha20-poly1305'],
    rootCertificates: Object.freeze([]),
    DEFAULT_MIN_VERSION: 'TLSv1.2',
    DEFAULT_MAX_VERSION: 'TLSv1.3',
    _parseAlpnProtocols: parseAlpnProtocols,
  };
  builtins.tls = builtins['node:tls'] = tls;
  builtins._tls_common = builtins['node:_tls_common'] = { createSecureContext, SecureContext };
  builtins._tls_wrap = builtins['node:_tls_wrap'] = { TLSSocket, Server, connect, createServer: tls.createServer };

  const { http } = builtins;
  if (!http) return;

  // What makes two connections to the same place different.
  const CONNECTION_OPTIONS = ['ca', 'cert', 'clientCertEngine', 'ciphers', 'key', 'pfx', 'rejectUnauthorized', 'servername', 'minVersion', 'maxVersion', 'secureProtocol', 'crl', 'honorCipherOrder', 'ecdhCurve', 'dhparam', 'secureOptions', 'sessionIdContext', 'sigalgs', 'privateKeyIdentifier', 'privateKeyEngine'];
  function HttpsAgent(options) {
    const agent = Reflect.construct(http.Agent, [options], new.target || HttpsAgent);
    agent.defaultPort = 443;
    agent.protocol = 'https:';
    return agent;
  }
  HttpsAgent.prototype = Object.create(http.Agent.prototype, { constructor: { value: HttpsAgent, configurable: true, writable: true } });
  Object.setPrototypeOf(HttpsAgent, http.Agent);
  Object.defineProperty(HttpsAgent, 'name', { value: 'Agent' });
  HttpsAgent.prototype.getName = function(options = {}) {
    let name = http.Agent.prototype.getName.call(this, options);
    for (const option of CONNECTION_OPTIONS) name += `:${options[option] === undefined ? '' : options[option]}`;
    // Sockets that a different check let through are not interchangeable.
    if (options.checkServerIdentity) name += `:${identityOf(options.checkServerIdentity)}`;
    return name;
  };
  HttpsAgent.prototype.createConnection = function(...args) { return connect(...args); };
  const identities = new WeakMap();
  let identityCount = 0;
  function identityOf(check) {
    if (!identities.has(check)) identities.set(check, identityCount += 1);
    return identities.get(check);
  }

  const globalAgent = new HttpsAgent({ keepAlive: true, scheduling: 'lifo', timeout: 5000 });
  const https = {
    Agent: HttpsAgent,
    globalAgent,
    Server: http.Server,
    createServer(options, listener) {
      if (typeof options === 'function') { listener = options; options = {}; }
      const server = http.createServer(listener);
      server.setSecureContext = (next = {}) => {
        server.secureContext = next.secureContext instanceof SecureContext ? next.secureContext : createSecureContext(next);
        if (next.ALPNProtocols !== undefined) server.alpnProtocols = parseAlpnProtocols(next.ALPNProtocols);
      };
      server.alpnProtocols = ['http/1.1'];
      server.setSecureContext(options || {});
      return refuse(server, 'https.Server');
    },
    request(input, options, callback) {
      if (typeof options === 'function') { callback = options; options = undefined; }
      const own = { _defaultAgent: https.globalAgent };
      if (typeof input === 'string' || input instanceof URL) return http.request(input, { ...options, ...own }, callback);
      return http.request({ ...input, ...options, ...own }, callback);
    },
    get(input, options, callback) {
      const request = https.request(input, options, callback);
      request.end();
      return request;
    },
  };
  builtins.https = builtins['node:https'] = https;
};
