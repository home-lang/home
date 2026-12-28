// Genuine same-global Script evaluation. This is not a contextification,
// V8-code-cache, interrupt, diagnostic-excerpt or dynamic-import implementation.
globalThis.__home_tool_vm_factory = function(nativeScript) {
  'use strict';
  const keys = Reflect.ownKeys;
  function unsupported(option) {
    const error = new Error('Home vm.runInThisContext does not support ' + option);
    error.code = 'ERR_HOME_UNSUPPORTED';
    throw error;
  }
  function invalid(name) {
    const error = new TypeError('Invalid vm.runInThisContext ' + name);
    error.code = 'ERR_INVALID_ARG_TYPE';
    throw error;
  }
  function runInThisContext(code, options) {
    const source = `${code}`;
    if (options === undefined) options = {};
    else if (typeof options === 'string') options = {filename: options};
    else if (options === null || typeof options !== 'object') invalid('options');
    for (const key of keys(options)) {
      if (key !== 'filename' && key !== 'lineOffset' && key !== 'columnOffset' && key !== 'displayErrors' && key !== 'timeout') unsupported(typeof key === 'symbol' ? 'symbol options' : key);
    }
    // Refuse unsupported cache/module loader options rather than silently ignoring them.
    for (const key of ['breakOnSigint', 'cachedData', 'produceCachedData', 'importModuleDynamically', 'microtaskMode', 'contextCodeGeneration']) {
      if (options[key] !== undefined) unsupported(key);
    }
    const filenameOption = options.filename;
    const filename = filenameOption === undefined ? 'evalmachine.<anonymous>' : filenameOption;
    if (typeof filename !== 'string') invalid('filename');
    if (options.lineOffset !== undefined && typeof options.lineOffset !== 'number') invalid('lineOffset');
    if (options.columnOffset !== undefined) {
      if (typeof options.columnOffset !== 'number') invalid('columnOffset');
      if (options.columnOffset !== 0) unsupported('columnOffset');
    }
    if (options.timeout !== undefined) {
      if (typeof options.timeout !== 'number') invalid('timeout');
      if (!Number.isInteger(options.timeout) || options.timeout <= 0) {
        const err = new RangeError('The value of "timeout" is out of range. It must be > 0.');
        err.code = 'ERR_OUT_OF_RANGE';
        throw err;
      }
    }
    const displayErrors = options.displayErrors;
    if (displayErrors !== undefined && typeof displayErrors !== 'boolean') invalid('displayErrors');
    // The default uses the host's genuine engine diagnostics. V8's optional
    // source-excerpt formatting is unavailable; jiti requests false explicitly.
    if (displayErrors === true) unsupported('displayErrors=true source excerpts');
    if (typeof nativeScript !== 'function') unsupported('missing native Script evaluator');
    return nativeScript(source, filename, options.lineOffset || 0, options.timeout || 0);
  }
  return {runInThisContext, _nativeRunScript: nativeScript};
};
