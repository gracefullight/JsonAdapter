/**
 * JsonAdapter 2.0
 * EKShin (GracefulLight)
 *
 * A tiny database adapter for legacy frontends: query PHP, Classic ASP,
 * JSP and .NET backends from a single JavaScript file through the global
 * `db` namespace.
 *
 * v1.0     160918  initialize
 * v1.1     161012  db.format.innerJoin added
 * v1.1.1   161017  db.fill textarea callback support
 * v1.2     161019  connect to a specific db through options.host
 * v2.0     202612  jQuery is no longer required: fetch and native
 *                  promises are used internally, while requests keep the
 *                  jQuery-style .done/.fail/.always interface. ESM and
 *                  UMD builds with TypeScript declarations.
 */

var debugMode = false;
var promiseMode = false;
var promiseArray = [];
var promiseCount = 0;
var filterArray = [];

var DEFAULT_ADAPTER_PATH = '/common/adapter';
var path = adapterPath() + '/json_adapter.php';
var uploadPath = adapterPath() + '/upload.php';

var html5UploadPossible = typeof FormData !== 'undefined';

export function get(p, url) {
  var params = {
    ja_host: p.host,
    ja_type: p.type === 'custom' ? 'getDBCust' : 'getDBFunc',
    ja_name: p.name,
    ja_param: p.param,
    ja_paging: p.paging,
    ja_decode: typeof p.decode === 'boolean' ? p.decode : undefined,
    ja_filter: filterArray.length > 0 ? filterArray : undefined,
  };
  params = url ? p : params;
  if (!url && filterArray.length > 0) {
    filterArray = [];
  }
  return request('get', params, url);
}

export function post(p, url) {
  var params = {
    ja_host: p.host,
    ja_type: 'setDBFunc',
    ja_name: p.name,
    ja_param: p.param,
  };
  params = url ? p : params;
  return request('post', params, url);
}

export function put(p, url) {
  var params = {
    ja_host: p.host,
    ja_type: 'setDBFunc',
    ja_name: p.name,
    ja_param: p.param,
    ja_filter: filterArray.length > 0 ? filterArray : undefined,
  };
  params = url ? p : params;
  if (!url && filterArray.length > 0) {
    filterArray = [];
  }
  return request('put', params, url);
}

function del(p, url) {
  var params = {
    ja_host: p.host,
    ja_type: 'setDBFunc',
    ja_name: p.name,
    ja_param: p.param,
    ja_filter: filterArray.length > 0 ? filterArray : undefined,
  };
  params = url ? p : params;
  if (!url && filterArray.length > 0) {
    filterArray = [];
  }
  return request('delete', params, url);
}

export { del as delete };

/**
 * filter queues a dynamic condition for the next get/put/delete call.
 * @param {string} col  column name
 * @param {string} sign comparison type (eq, lt, in, btw, like, ...)
 * @param {*}      val  comparison value (array for in/btw/notin signs)
 * @param {string} [fmt] column formatting hint
 */
export function filter(col, sign, val, fmt) {
  if (!(col && sign)) {
    return false;
  }

  if (
    ['btw', 'between', 'in', 'i', 'notin', 'ni'].indexOf(
      String(sign).toLowerCase(),
    ) !== -1
  ) {
    if (!Array.isArray(val)) {
      dbLog('value must be array');
      return false;
    }
  }

  filterArray.push({
    column: col,
    sign: sign,
    value: val === undefined || val === null ? '' : val,
    format: fmt || '',
  });
  return undefined;
}

export function debug(bool) {
  if (typeof bool === 'boolean') {
    debugMode = bool;
  } else if (typeof bool === 'number') {
    debugMode = bool === 1;
  }
}

export function log(d) {
  return dbLog(d);
}

export const promise = {
  start: function () {
    promiseMode = true;
    promiseArray = [];
    promiseCount = 0;
  },
  /**
   * ends the promise session and returns a deferred that settles once
   * every collected request has settled.
   * @return {JaDeferred} deferred resolving like jQuery $.when
   */
  end: function () {
    promiseMode = false;
    var pending = promiseArray;
    promiseArray = [];
    promiseCount = pending.length;
    return whenAll(pending);
  },
  /**
   * inspects the $.when-style arguments of an end() callback.
   * @param {object} args    the callback arguments
   * @param {boolean} parsing when true returns the parsed data set
   * @return {array|boolean} data set or success flag
   */
  result: function (args, parsing) {
    var parse = typeof parsing === 'boolean' ? parsing : false;

    var successFlag = true;
    var lengthFlag = promiseCount === 1;
    var entries = lengthFlag ? [args] : Array.prototype.slice.call(args);

    var resultArr = [];
    for (let i = 0; i < entries.length; i++) {
      const data = entries[i][0];
      const status = entries[i][1];
      const xhr = entries[i][2];
      if (status !== 'success' || !data.code) {
        successFlag = false;
        dbLog('promise error : ' + i);
        dbLog(xhr);
        break;
      }

      if (parse) {
        resultArr.push(data);
      }
    }
    return parse ? resultArr : successFlag;
  },
  /**
   * set overrides the collected promise array, for hand-rolled requests.
   * @param {array} pArray [promise array]
   */
  set: function (pArray) {
    if (pArray && Array.isArray(pArray)) {
      dbLog('promise Array setting!!');
      promiseArray = pArray;
    }
  },
};

export const file = {
  /**
   * upload posts the first file of an input as multipart form data.
   * @param {object}   option   target, folder and optional type/size/pixel
   * @param {Function} callback called with the parsed server response
   */
  upload: function (option, callback) {
    if (option.folder && option.target) {
      const input = document.getElementById(option.target);
      if (!input) {
        dbLog('upload parameter error');
        return;
      }

      if (html5UploadPossible) {
        input.addEventListener('change', function (e) {
          e.preventDefault();
          var source = e.dataTransfer || e.target;
          var selected = source && source.files && source.files[0];

          var formData = new FormData();
          formData.append('file', selected);
          formData.append('folder', option.folder);

          if (option.type) {
            formData.append('type', option.type);
          }
          if (option.size) {
            formData.append('size', option.size);
          }
          if (option.pixel) {
            formData.append('width', option.pixel[0]);
            formData.append('height', option.pixel[1]);
          }

          fetch(uploadPath, { method: 'post', body: formData })
            .then(function (response) {
              return response.json();
            })
            .then(function (result) {
              callback(result);
            })
            .catch(function (error) {
              dbLog('file upload failed');
              dbLog(error);
            });
        });
      } else {
        input.addEventListener('change', function () {
          var t = new Date().getTime();
          var jaTarget = 'JA_Form' + t;

          var form = document.createElement('form');
          form.id = jaTarget;
          form.action = uploadPath;
          form.method = 'post';
          form.enctype = 'multipart/form-data';
          form.target = jaTarget;

          var target = this;
          target.parentNode.insertBefore(form, target);
          form.appendChild(target);

          form.appendChild(dummyInput('folder', option.folder, t));
          if (option.type) {
            form.appendChild(dummyInput('type', option.type, t));
          }
          if (option.size) {
            form.appendChild(dummyInput('size', option.size, t));
          }
          if (option.pixel) {
            form.appendChild(dummyInput('width', option.pixel[0], t));
            form.appendChild(dummyInput('height', option.pixel[1], t));
          }

          var iframe = document.createElement('iframe');
          iframe.name = jaTarget;
          iframe.style.display = 'none';
          document.body.appendChild(iframe);

          iframe.addEventListener('load', function () {
            var doc = iframe.contentWindow
              ? iframe.contentWindow.document
              : iframe.contentDocument
                ? iframe.contentDocument
                : iframe.document;
            var root = doc.documentElement ? doc.documentElement : doc.body;
            var result = root.textContent ? root.textContent : root.innerText;
            try {
              callback(JSON.parse(result));
            } catch (error) {
              dbLog('file upload failed');
              dbLog(error);
            }

            form.parentNode.insertBefore(target, form);
            form.parentNode.removeChild(form);
            iframe.parentNode.removeChild(iframe);
          });

          form.submit();
        });
      }
    } else {
      dbLog('upload parameter error');
    }
  },

  delete: function (file, _callback) {
    if (file) {
      // upload.php가 delete 메소드로 파일을 삭제하도록 만들 예정
    }
  },
};

/**
 * fill writes a data object into the matching named form controls.
 * Values are written as text, never as HTML.
 * @param {object}   obj  data keyed by element name
 * @param {object}   opt  optional per-field callback hooks
 * @param {boolean}  bool when true only calls the hooks
 */
export function fill(obj, opt, bool) {
  Object.keys(obj || {}).forEach(function (key) {
    var elements = document.querySelectorAll(
      '[name="' + escapeSelectorValue(key) + '"]',
    );
    if (elements.length === 0) {
      return;
    }

    var first = elements[0];
    switch (first.tagName) {
      case 'INPUT': {
        const type = (first.getAttribute('type') || '').toLowerCase();
        if (type === 'radio' || type === 'checkbox') {
          Array.prototype.forEach.call(elements, function (element) {
            if (element.getAttribute('value') === String(obj[key])) {
              element.checked = true;
            }
          });
        } else {
          setAllValues(elements, obj[key]);
        }
        break;
      }
      case 'SELECT':
        setAllValues(elements, obj[key]);
        break;
      case 'TEXTAREA':
        if (opt && opt[key]) {
          if (bool) {
            opt[key](obj[key]);
          } else {
            setAllValues(elements, opt[key](obj[key]));
          }
        } else {
          setAllValues(elements, obj[key]);
        }
        break;
      default:
        if (opt && opt[key]) {
          if (bool) {
            opt[key](obj[key]);
          } else {
            setAllText(elements, opt[key](obj[key]));
          }
        } else {
          setAllText(elements, obj[key]);
        }
        break;
    }
  });
}

export const format = {
  /**
   * innerJoin merges two result sets on a shared column.
   * @param {array}  left   left table
   * @param {array}  right  right table
   * @param {string} by     join column
   * @param {array}  select columns to pick
   * @param {*}      omit   when set, excludes the select columns instead
   * @return {array} joined rows
   */
  innerJoin: function (left, right, by, select, omit) {
    var together = [];
    var length = 0;
    var selected = null;
    if (select) {
      selected = {};
      select.forEach(function (x) {
        selected[x] = 1;
      });
    }

    function fields(it) {
      var f = {};
      var k;
      for (k in it) {
        if (!selected) {
          f[k] = 1;
          continue;
        }

        if (omit ? !selected[k] : selected[k]) {
          f[k] = 1;
        }
      }
      return f;
    }

    function add(it) {
      if (it[by] === undefined || it[by] === null) {
        return;
      }
      var pkey = '.' + it[by];
      var pobj = {};
      if (!together[pkey]) {
        together[pkey] = pobj;
        together[length++] = pobj;
      }
      pobj = together[pkey];
      for (var k in fields(it)) {
        pobj[k] = it[k];
      }
    }

    left.map(add);
    right.map(add);
    return together;
  },
};

/**
 * request performs the actual call and returns a jQuery-style deferred.
 * @param {string} method http method
 * @param {object} params request payload
 * @param {string} url    optional custom endpoint
 * @return {JaDeferred} deferred resolving with (data, status, response)
 */
function request(method, params, url) {
  dbLog('JsonAdapter::' + method);
  dbLog(params);

  var target = url || path;
  var settings = {
    method: method,
    headers: {
      'content-type': 'application/json; charset=UTF-8',
      'x-ja-callfrom':
        typeof document !== 'undefined' && document.location
          ? document.location.href
          : '',
      'x-ja-calltime': String(Math.round(new Date().getTime() / 1000)),
      'cache-control': 'no-cache',
    },
  };

  if (method === 'get') {
    const query = buildQueryParam(params);
    if (query) {
      target += (target.indexOf('?') === -1 ? '?' : '&') + query;
    }
  } else {
    settings.body = JSON.stringify(params);
  }

  var native = fetch(target, settings)
    .then(function (response) {
      if (!response.ok) {
        throw jaError(response, 'error', null);
      }
      return response
        .json()
        .catch(function () {
          throw jaError(response, 'parsererror', null);
        })
        .then(function (data) {
          return { jaArgs: [data, 'success', response] };
        });
    })
    .catch(function (error) {
      if (error && Array.isArray(error.jaArgs)) {
        throw error;
      }
      throw jaError(null, 'error', error);
    });

  if (promiseMode) {
    promiseArray.push(wrap(native));
  }

  return wrap(native);
}

/**
 * wrap turns an internal promise (resolving/rejecting with an arguments
 * array) into a jQuery-style deferred.
 * @param {Promise} native promise resolving [data, status, response]
 * @return {JaDeferred} deferred
 */
function wrap(native) {
  var state = 'pending';

  native.then(
    function () {
      state = 'resolved';
    },
    function () {
      state = 'rejected';
    },
  );
  // jQuery silently ignores rejections without a fail handler
  native.catch(function () {});

  var deferred = {
    // biome-ignore lint/suspicious/noThenProperty: jQuery-style deferred API
    then: function (onOk, onErr) {
      return wrap(
        native.then(
          onOk
            ? function (value) {
                return onOk.apply(undefined, toArgs(value));
              }
            : undefined,
          onErr
            ? function (reason) {
                return onErr.apply(undefined, toErrorArgs(reason));
              }
            : undefined,
        ),
      );
    },
    catch: function (onErr) {
      return this.then(undefined, onErr);
    },
    finally: function (onFinally) {
      return wrap(
        native.then(
          function (args) {
            if (onFinally) {
              onFinally();
            }
            return args;
          },
          function (args) {
            if (onFinally) {
              onFinally();
            }
            throw args;
          },
        ),
      );
    },
    done: function (callback) {
      tap(native, callback);
      return deferred;
    },
    fail: function (callback) {
      tap(native, undefined, callback);
      return deferred;
    },
    always: function (callback) {
      tap(native, callback, callback);
      return deferred;
    },
    state: function () {
      return state;
    },
    promise: function () {
      return deferred;
    },
  };
  deferred.__jaNative = native;
  return deferred;
}

/**
 * tap runs a callback with the spread arguments and logs anything the
 * callback throws or the request rejected with, so optional handlers
 * behave like jQuery's (no unhandled rejections).
 */
function tap(native, onOk, onErr) {
  native
    .then(
      onOk
        ? function (value) {
            return onOk.apply(undefined, toArgs(value));
          }
        : undefined,
      onErr
        ? function (reason) {
            return onErr.apply(undefined, toErrorArgs(reason));
          }
        : undefined,
    )
    .catch(function (error) {
      dbLog(error);
    });
}

/**
 * whenAll settles like jQuery $.when: a single thenable resolves with its
 * own arguments, several thenables resolve with an arguments list, and the
 * first failure rejects the whole deferred.
 * @param {array} thenables deferreds or thenables
 * @return {JaDeferred} combined deferred
 */
function whenAll(thenables) {
  var natives = thenables.map(toNativeArgs);
  return wrap(
    new Promise(function (resolve, reject) {
      if (natives.length === 0) {
        resolve([]);
        return;
      }
      if (natives.length === 1) {
        natives[0].then(resolve, reject);
        return;
      }

      var remaining = natives.length;
      var settled = new Array(natives.length);
      var failed = false;
      natives.forEach(function (native, index) {
        native.then(
          function (value) {
            if (failed) {
              return;
            }
            settled[index] = toArgs(value);
            remaining -= 1;
            if (remaining === 0) {
              resolve(settled);
            }
          },
          function (args) {
            if (failed) {
              return;
            }
            failed = true;
            reject(args);
          },
        );
      });
    }),
  );
}

/**
 * toNativeArgs normalizes a thenable into a promise resolving with an
 * arguments array.
 */
function toNativeArgs(thenable) {
  if (thenable && thenable.__jaNative) {
    return thenable.__jaNative;
  }
  return Promise.resolve(thenable).then(toArgs);
}

/**
 * toArgs normalizes a settled success value into the (data, status,
 * response) argument array of a deferred callback. Internal request
 * promises carry a jaArgs marker so array-shaped payloads are not
 * mistaken for argument arrays; plain thenable results become their
 * own arguments.
 */
function toArgs(value) {
  if (value && Array.isArray(value.jaArgs)) {
    return value.jaArgs;
  }
  if (Array.isArray(value)) {
    return value;
  }
  return [value, 'success', undefined];
}

/**
 * toErrorArgs normalizes a rejection reason into the (response, status,
 * cause) argument array of a deferred callback.
 */
function toErrorArgs(reason) {
  if (reason && Array.isArray(reason.jaArgs)) {
    return reason.jaArgs;
  }
  return [null, 'error', reason];
}

/**
 * jaError tags a rejection payload so network failures keep their
 * (response, status, error) shape through catch blocks.
 */
function jaError(response, status, cause) {
  var error = cause instanceof Error ? cause : new Error(status);
  error.jaArgs = [response, status, cause];
  return error;
}

/**
 * buildQueryParam serializes an object the way jQuery $.param does, so
 * legacy backends keep reading their query strings.
 * @param {object} params request payload
 * @return {string} encoded query string without the leading ?
 */
function buildQueryParam(params) {
  var parts = [];
  if (params && typeof params === 'object') {
    Object.keys(params).forEach(function (key) {
      addQueryPart(key, params[key], parts);
    });
  }
  return parts.join('&');
}

function addQueryPart(key, value, parts) {
  if (value === undefined) {
    return;
  }
  if (Array.isArray(value)) {
    value.forEach(function (item, index) {
      var nested = item !== null && typeof item === 'object';
      addQueryPart(nested ? key + '[' + index + ']' : key + '[]', item, parts);
    });
    return;
  }
  if (value !== null && typeof value === 'object') {
    Object.keys(value).forEach(function (name) {
      addQueryPart(key + '[' + name + ']', value[name], parts);
    });
    return;
  }
  parts.push(
    encodeURIComponent(key) +
      '=' +
      (value === null ? '' : encodeURIComponent(value)),
  );
}

function setAllValues(elements, value) {
  Array.prototype.forEach.call(elements, function (element) {
    element.value = value;
  });
}

function setAllText(elements, value) {
  Array.prototype.forEach.call(elements, function (element) {
    element.textContent = value;
  });
}

/**
 * escapeSelectorValue makes a string safe inside a double quoted CSS
 * attribute selector.
 * @param {*} value value to interpolate
 * @return {string} escaped value
 */
function escapeSelectorValue(value) {
  return String(value).replace(/\\/g, '\\\\').replace(/"/g, '\\"');
}

function dummyInput(name, value, t) {
  var input = document.createElement('input');
  input.type = 'hidden';
  input.name = name;
  input.value = value;
  input.className = 'JA_Dummy' + t;
  return input;
}

/**
 * adapterPath finds the directory this script was served from.
 * @return {string} adapter directory or the legacy default
 */
function adapterPath() {
  var script = '';
  if (typeof document !== 'undefined' && document.currentScript) {
    script = document.currentScript.src || '';
  } else if (typeof document !== 'undefined') {
    const scripts = document.getElementsByTagName('script');
    if (scripts.length > 0) {
      script = scripts[scripts.length - 1].src || '';
    }
  }
  return script.substring(0, script.lastIndexOf('/')) || DEFAULT_ADAPTER_PATH;
}

function dateFormatter(d) {
  return (
    d.getFullYear() +
    '.' +
    (d.getMonth() + 1) +
    '.' +
    d.getDate() +
    ' ' +
    d.getHours() +
    ':' +
    d.getMinutes() +
    ':' +
    d.getSeconds() +
    '.' +
    d.getMilliseconds()
  );
}

function dbLog(msg) {
  if (debugMode) {
    console.log('[' + dateFormatter(new Date()) + '] ' + msg);
  }
}
