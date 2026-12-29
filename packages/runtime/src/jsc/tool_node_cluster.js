// Lazy-loaded node:cluster compatibility module.
globalThis.__home_tool_init_cluster = function(deps) {
  'use strict';
  const { builtins, Buffer, EventEmitter, nodeErr } = deps;
  // Real node:cluster primary & worker coordination backed by child_process.fork
  if (builtins.cluster) {
    const clusterMod = builtins.cluster;
    const rawWorkerIdEnv = globalThis.process && globalThis.process.env
      ? (globalThis.process.env.HOME_CLUSTER_WORKER_ID !== undefined
        ? globalThis.process.env.HOME_CLUSTER_WORKER_ID
        : globalThis.process.env.NODE_UNIQUE_ID)
      : undefined;
    const isWorkerMode = rawWorkerIdEnv !== undefined;
    if (isWorkerMode && globalThis.process && globalThis.process.env) {
      if (typeof globalThis.process.env.HOME_CLUSTER_TLS_TICKET_KEYS === 'string' && globalThis.process.env.HOME_CLUSTER_TLS_TICKET_KEYS.length === 96) {
        builtins._homeClusterTlsTicketKeysHex = globalThis.process.env.HOME_CLUSTER_TLS_TICKET_KEYS;
      }
      delete globalThis.process.env.HOME_CLUSTER_WORKER_ID;
      delete globalThis.process.env.HOME_CLUSTER_TLS_TICKET_KEYS;
      delete globalThis.process.env.NODE_UNIQUE_ID;
    }
    if (!builtins._clusterTlsClientSessions) builtins._clusterTlsClientSessions = new Map();
    let nextWorkerId = 0;

    class ClusterWorker extends EventEmitter {
      constructor(options = {}) {
        super();
        const opts = options && typeof options === 'object' ? options : {};
        this.id = opts.id || 0;
        this.process = opts.process;
        this.exitedAfterDisconnect = undefined;
        this._state = opts.state || 'none';
      }
      get state() {
        return this._state;
      }
      isDead() {
        if (isWorkerMode && this.process === globalThis.process) {
          return this._state === 'dead';
        }
        return !this.process || this.process.exitCode != null || this.process.signalCode != null;
      }
      isConnected() {
        return Boolean(this.process && this.process.connected);
      }
      send(message, sendHandle, options, callback) {
        let cb = callback;
        if (typeof sendHandle === 'function') cb = sendHandle;
        else if (typeof options === 'function') cb = options;
        if (!this.process || !this.process.connected || typeof this.process.send !== 'function') {
          if (typeof cb === 'function') {
            const err = nodeErr('ERR_IPC_CHANNEL_CLOSED', 'Channel closed');
            process.nextTick(() => cb(err));
          }
          return false;
        }
        const args = [message];
        if (arguments.length >= 2 && sendHandle !== undefined) args.push(sendHandle);
        if (arguments.length >= 3 && options !== undefined) args.push(options);
        if (arguments.length >= 4 && callback !== undefined) args.push(callback);
        return this.process.send(...args);
      }
      kill(signal) {
        this.exitedAfterDisconnect = true;
        if (isWorkerMode) {
          const finish = () => {
            if (this.process && this.process.connected && typeof this.process.disconnect === 'function') {
              try { this.process.disconnect(); } catch {}
            }
            setTimeout(() => {
              if (globalThis.process && typeof globalThis.process.exit === 'function') globalThis.process.exit(0);
            }, 10).unref();
          };
          if (this.process && this.process.connected && typeof this.process.send === 'function') {
            try { this.process.send({ cmd: 'HOME_CLUSTER', act: 'suicide' }, finish); return; } catch {}
          }
          finish();
          return;
        }
        if (this.process && typeof this.process.kill === 'function') {
          this.process.kill(signal || 'SIGTERM');
        }
      }
      destroy(signal) {
        this.exitedAfterDisconnect = true;
        if (this.isConnected()) {
          this.once('disconnect', () => this.kill(signal));
          this.disconnect();
        } else {
          this.kill(signal);
        }
      }
      disconnect() {
        this.exitedAfterDisconnect = true;
        if (this.process && this.process.connected) {
          const doDisc = () => {
            if (isWorkerMode && typeof clusterMod._closeServersAndDisconnect === 'function') {
              clusterMod._closeServersAndDisconnect();
              return;
            }
            if (this.process && this.process.connected && typeof this.process.disconnect === 'function') {
              try { this.process.disconnect(); } catch {}
            }
          };
          if (typeof this.process.send === 'function') {
            if (isWorkerMode) {
              try { this.process.send({ cmd: 'HOME_CLUSTER', act: 'suicide' }, doDisc); return this; } catch {}
            } else {
              // Let the worker close its servers and disconnect cleanly before tearing down IPC.
              try { this.process.send({ cmd: 'HOME_CLUSTER', act: 'disconnect' }); return this; } catch {}
            }
          }
          doDisc();
        }
        return this;
      }
    }

    function ClusterWorkerCtor(options) {
      if (!(this instanceof ClusterWorkerCtor)) return new ClusterWorkerCtor(options);
      return Reflect.construct(ClusterWorker, arguments, new.target || ClusterWorkerCtor);
    }
    ClusterWorkerCtor.prototype = ClusterWorker.prototype;
    Object.setPrototypeOf(ClusterWorkerCtor, ClusterWorker);
    ClusterWorker.prototype.constructor = ClusterWorkerCtor;
    clusterMod.Worker = ClusterWorkerCtor;
    clusterMod.SCHED_NONE = 1;
    clusterMod.SCHED_RR = 2;
    const envSched = globalThis.process && globalThis.process.env ? globalThis.process.env.NODE_CLUSTER_SCHED_POLICY : undefined;
    clusterMod.schedulingPolicy = envSched === 'none'
      ? clusterMod.SCHED_NONE
      : (envSched === 'rr' ? clusterMod.SCHED_RR : clusterMod.SCHED_RR);
    clusterMod.isWorker = isWorkerMode;
    clusterMod.isPrimary = !isWorkerMode;
    clusterMod.isMaster = !isWorkerMode;

    if (isWorkerMode) {
      const wid = Number(rawWorkerIdEnv) || 1;
      const w = new ClusterWorker({ id: wid, process: globalThis.process });
      w._state = 'online';
      const workerServers = new Set();
      let closingWorker = false;
      const closeServersAndDisconnect = () => {
        if (closingWorker) return;
        closingWorker = true;
        const finishDisconnect = () => {
          if (globalThis.process && globalThis.process.connected && typeof globalThis.process.disconnect === 'function') {
            try { globalThis.process.disconnect(); } catch {}
          }
        };
        const servers = Array.from(workerServers);
        if (servers.length === 0) {
          finishDisconnect();
          return;
        }
        let pending = servers.length;
        const onOneClosed = () => {
          if (--pending <= 0) finishDisconnect();
        };
        for (const srv of servers) {
          try {
            if (srv && typeof srv.close === 'function' && srv.listening) {
              srv.close(onOneClosed);
            } else {
              onOneClosed();
            }
          } catch {
            onOneClosed();
          }
        }
      };
      clusterMod._closeServersAndDisconnect = closeServersAndDisconnect;
      let nextSharedQueryId = 1;
      const pendingSharedQueries = new Map();
      clusterMod._requestSharedListen = (info, cb) => {
        if (!globalThis.process || !globalThis.process.connected || typeof globalThis.process.send !== 'function') {
          queueMicrotask(() => cb(null));
          return;
        }
        const reqId = nextSharedQueryId++;
        pendingSharedQueries.set(reqId, cb);
        try {
          globalThis.process.send({ cmd: 'HOME_CLUSTER', act: 'queryShared', reqId, port: info.port, host: info.host });
        } catch {
          pendingSharedQueries.delete(reqId);
          queueMicrotask(() => cb(null));
        }
      };
      clusterMod._getServer = function _getServer(obj, options, cb) {
        const handle = {
          closed: false,
          close(closeCb) {
            this.closed = true;
            if (typeof closeCb === 'function') queueMicrotask(closeCb);
          },
          unref() { return this; },
          ref() { return this; },
        };
        queueMicrotask(() => {
          if (typeof cb === 'function') cb(0, handle);
        });
      };
      clusterMod._notifyListening = (srv) => {
        if (!srv) return;
        workerServers.add(srv);
        if (typeof srv.once === 'function') {
          srv.once('close', () => workerServers.delete(srv));
        }
        let rawAddr = null;
        try { rawAddr = typeof srv.address === 'function' ? srv.address() : null; } catch {}
        let addrObj;
        if (typeof rawAddr === 'string') {
          addrObj = { address: rawAddr, port: undefined, addressType: -1 };
        } else if (rawAddr && typeof rawAddr === 'object') {
          addrObj = {
            address: rawAddr.address || '',
            port: typeof rawAddr.port === 'number' ? rawAddr.port : 0,
            addressType: rawAddr.family === 'IPv6' ? 6 : 4,
            family: rawAddr.family || 'IPv4',
          };
        } else {
          addrObj = { address: '', port: 0, addressType: 4, family: 'IPv4' };
        }
        if (globalThis.process && globalThis.process.connected && typeof globalThis.process.send === 'function') {
          try {
            globalThis.process.send({
              cmd: 'HOME_CLUSTER',
              act: 'listening',
              address: addrObj,
              exclusive: Boolean(srv._clusterExclusive),
            });
          } catch {}
        }
      };
      if (globalThis.process && typeof globalThis.process.on === 'function') {
        const handleClusterCtrl = (msg) => {
          if (msg.act === 'disconnect') {
            w.exitedAfterDisconnect = true;
            closeServersAndDisconnect();
          } else if (msg.act === 'querySharedReply') {
            const cb = pendingSharedQueries.get(msg.reqId);
            if (cb) {
              pendingSharedQueries.delete(msg.reqId);
              cb(msg.address || null);
            }
          } else if (msg.act === 'tlsClientSession' && typeof msg.localPort === 'number') {
            if (builtins._clusterTlsClientSessions) {
              if (builtins._clusterTlsClientSessions.size > 1024) builtins._clusterTlsClientSessions.clear();
              builtins._clusterTlsClientSessions.set(msg.localPort, String(msg.ticketKeyHex || ''));
            }
          }
        };
        globalThis.process._onHomeClusterMsg = handleClusterCtrl;
        globalThis.process.on('message', (msg, handle) => {
          if (msg && typeof msg === 'object' && (msg.cmd === 'HOME_CLUSTER' || msg.cmd === 'NODE_CLUSTER')) {
            handleClusterCtrl(msg);
            return;
          }
          w.emit('message', msg, handle);
        });
        globalThis.process.on('error', (err) => {
          w.emit('error', err);
        });
        globalThis.process.on('disconnect', () => {
          w._state = 'disconnected';
          w.emit('disconnect');
          if (!w.exitedAfterDisconnect) {
            if (globalThis.process && typeof globalThis.process.exit === 'function') {
              globalThis.process.exit(0);
            }
          }
        });
        if (globalThis.process.connected && typeof globalThis.process.send === 'function') {
          try { globalThis.process.send({ cmd: 'HOME_CLUSTER', act: 'online' }); } catch {}
        }
      }
      clusterMod.worker = w;
      clusterMod.workers = undefined;
    } else {
      clusterMod.workers = {};
      clusterMod.settings = {};
      const sharedListeners = new Map();
      let initialized = false;
      clusterMod.setupPrimary = function setupPrimary(settings) {
        const s = settings && typeof settings === 'object' ? Object.assign({}, settings) : {};
        if (s.schedulingPolicy !== undefined && s.schedulingPolicy !== clusterMod.SCHED_NONE && s.schedulingPolicy !== clusterMod.SCHED_RR) {
          throw nodeErr('ERR_INVALID_ARG_VALUE', `The property 'settings.schedulingPolicy' is invalid. Received ${s.schedulingPolicy}`, TypeError);
        }
        if (s.inspectPort !== undefined && typeof s.inspectPort !== 'function') {
          if (typeof s.inspectPort !== 'number') {
            throw nodeErr('ERR_INVALID_ARG_TYPE', 'The "settings.inspectPort" property must be of type number or function.', TypeError);
          }
          if (!Number.isInteger(s.inspectPort) || s.inspectPort < 0 || s.inspectPort > 65535) {
            throw nodeErr('ERR_OUT_OF_RANGE', `The value of "settings.inspectPort" is out of range. Received ${s.inspectPort}`, RangeError);
          }
        }
        if (Array.isArray(s.args)) s.args = s.args.slice();
        if (Array.isArray(s.execArgv)) s.execArgv = s.execArgv.slice();
        const defaults = {
          args: (globalThis.process && Array.isArray(globalThis.process.argv)) ? globalThis.process.argv.slice(2) : [],
          exec: (globalThis.process && Array.isArray(globalThis.process.argv) && globalThis.process.argv[1]) ? globalThis.process.argv[1] : '',
          execArgv: (globalThis.process && Array.isArray(globalThis.process.execArgv)) ? globalThis.process.execArgv.slice() : [],
          silent: false,
        };
        clusterMod.settings = Object.assign(defaults, clusterMod.settings, s);
        if (s.schedulingPolicy !== undefined) clusterMod.schedulingPolicy = s.schedulingPolicy;
        initialized = true;
        const setupSnap = Object.assign({}, clusterMod.settings);
        const sched = (globalThis.process && typeof globalThis.process.nextTick === 'function') ? globalThis.process.nextTick : queueMicrotask;
        sched(() => clusterMod.emit('setup', setupSnap));
      };
      clusterMod.setupMaster = clusterMod.setupPrimary;
      clusterMod.fork = function fork(env) {
        if (!initialized) clusterMod.setupPrimary();
        if (!builtins._homeClusterTlsTicketKeysHex) {
          const tkBuf = (builtins.crypto && typeof builtins.crypto.randomBytes === 'function')
            ? builtins.crypto.randomBytes(48)
            : Buffer.alloc(48, 1);
          builtins._homeClusterTlsTicketKeysHex = tkBuf.toString('hex');
        }
        if (!builtins._broadcastClusterTlsSession) {
          builtins._broadcastClusterTlsSession = function broadcastClusterTlsSession(localPort, ticketKeyHex) {
            if (!localPort || !clusterMod.workers) return;
            for (const wid of Object.keys(clusterMod.workers)) {
              const wk = clusterMod.workers[wid];
              if (wk && wk.process && wk.process.connected && typeof wk.process.send === 'function') {
                try {
                  wk.process.send({ cmd: 'HOME_CLUSTER', act: 'tlsClientSession', localPort, ticketKeyHex: String(ticketKeyHex || '') });
                } catch {}
              }
            }
          };
        }
        const id = ++nextWorkerId;
        const workerEnv = Object.assign({}, globalThis.process ? globalThis.process.env : {}, env || {}, {
          NODE_UNIQUE_ID: String(id),
          HOME_CLUSTER_WORKER_ID: String(id),
          HOME_CLUSTER_TLS_TICKET_KEYS: builtins._homeClusterTlsTicketKeysHex,
        });
        const s = clusterMod.settings;
        const forkOpts = {
          env: workerEnv,
          cwd: s.cwd,
          execPath: s.execPath,
          execArgv: Array.isArray(s.execArgv) ? s.execArgv.slice() : undefined,
          silent: Boolean(s.silent),
        };
        if (s.serialization !== undefined) forkOpts.serialization = s.serialization;
        if (s.windowsHide !== undefined) forkOpts.windowsHide = s.windowsHide;
        if (s.stdio !== undefined) forkOpts.stdio = s.stdio;
        if (s.uid !== undefined) forkOpts.uid = s.uid;
        if (s.gid !== undefined) forkOpts.gid = s.gid;
        const cp = builtins.child_process;
        const child = (cp && typeof cp.fork === 'function' && s.exec)
          ? cp.fork(s.exec, s.args || [], forkOpts)
          : Object.assign(new EventEmitter(), {
              connected: true, exitCode: null, signalCode: null,
              send(_m, _h, _o, cb) { const fn = typeof _h === 'function' ? _h : (typeof _o === 'function' ? _o : cb); if (typeof fn === 'function') process.nextTick(fn); return true; },
              disconnect() { this.connected = false; process.nextTick(() => { this.emit('disconnect'); this.exitCode = 0; this.emit('exit', 0, null); }); },
              kill() { this.connected = false; this.exitCode = 0; process.nextTick(() => this.emit('exit', 0, null)); },
            });
        const worker = new ClusterWorker({ id, process: child });
        clusterMod.workers[id] = worker;
        let onlineEmitted = false;
        const emitOnline = () => {
          if (onlineEmitted || worker.isDead()) return;
          onlineEmitted = true;
          worker._state = 'online';
          worker.emit('online');
          clusterMod.emit('online', worker);
        };
        child.on('message', (msg, handle) => {
          if (msg && typeof msg === 'object' && (msg.cmd === 'HOME_CLUSTER' || msg.cmd === 'NODE_CLUSTER')) {
            if (msg.act === 'online') emitOnline();
            else if (msg.act === 'suicide') worker.exitedAfterDisconnect = true;
            else if (msg.act === 'listening') {
              if (!msg.exclusive && msg.address && typeof msg.address.port === 'number' && msg.address.port > 0) {
                const portKey = String(msg.address.port);
                let rec = sharedListeners.get(portKey);
                if (!rec) {
                  rec = { address: msg.address, owners: new Set() };
                  sharedListeners.set(portKey, rec);
                }
                rec.owners.add(id);
              }
              worker._state = 'listening';
              worker.emit('listening', msg.address);
              clusterMod.emit('listening', worker, msg.address);
            } else if (msg.act === 'queryShared') {
              const rec = sharedListeners.get(String(msg.port));
              try {
                child.send({
                  cmd: 'HOME_CLUSTER',
                  act: 'querySharedReply',
                  reqId: msg.reqId,
                  address: rec ? rec.address : null,
                });
              } catch {}
            }
            return;
          }
          worker.emit('message', msg, handle);
          clusterMod.emit('message', worker, msg, handle);
        });
        child.on('error', (err) => worker.emit('error', err));
        let disconnected = false;
        const emitDisconnect = () => {
          if (disconnected) return;
          disconnected = true;
          for (const [pk, rec] of sharedListeners.entries()) {
            rec.owners.delete(id);
            if (rec.owners.size === 0) sharedListeners.delete(pk);
          }
          if (worker.exitedAfterDisconnect === undefined) worker.exitedAfterDisconnect = false;
          worker._state = 'disconnected';
          delete clusterMod.workers[id];
          worker.emit('disconnect');
          clusterMod.emit('disconnect', worker);
        };
        child.on('disconnect', emitDisconnect);
        child.on('exit', (code, signal) => {
          emitDisconnect();
          worker._state = 'dead';
          worker.emit('exit', code, signal);
          clusterMod.emit('exit', worker, code, signal);
        });
        clusterMod.emit('fork', worker);
        return worker;
      };
      clusterMod.disconnect = function disconnect(cb) {
        const workers = Object.values(clusterMod.workers);
        if (workers.length === 0) {
          if (typeof cb === 'function') process.nextTick(cb);
          return;
        }
        let remaining = workers.length;
        const onDone = () => {
          if (--remaining === 0 && typeof cb === 'function') process.nextTick(cb);
        };
        for (const w of workers) {
          if (w.isDead()) { onDone(); continue; }
          let settled = false;
          const finish = () => { if (!settled) { settled = true; onDone(); } };
          w.once('disconnect', finish);
          w.once('exit', finish);
          w.disconnect();
        }
      };
    }
    builtins['node:cluster'] = clusterMod;
  }

  const clusterModW4 = builtins.cluster || builtins['node:cluster'];
  if (clusterModW4 && !Object.prototype.hasOwnProperty.call(clusterModW4, '_maxListeners')) {
    clusterModW4._maxListeners = undefined;
    if (builtins['node:cluster'] && builtins['node:cluster'] !== clusterModW4) {
      builtins['node:cluster']._maxListeners = undefined;
    }
  }

  return builtins.cluster;
};
