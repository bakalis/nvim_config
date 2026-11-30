// Runs one .http script for javascript.lua: reads {script, response, globals, variables} as JSON on
// stdin and writes back what the script changed. Started with `node --permission` (no files, network,
// processes or workers) and with code generation from strings disabled.
//
// The script runs in a separate vm context which is given no Node object at all, only the input as a
// string: `process`, `require` and the rest do not exist there (the permission mode alone would still
// allow process.kill).
"use strict";
const fs = require("fs");
const vm = require("vm");

// Evaluated inside the sandbox: the IntelliJ HTTP Client objects a script sees
const bootstrap = `
(() => {
  "use strict";
  const input = JSON.parse(__input);
  delete globalThis.__input;

  const has = (object, key) => Object.prototype.hasOwnProperty.call(object, key);
  const table = (values) => Object.assign(Object.create(null), values);
  const text = (value) => (typeof value === "string" ? value : String(JSON.stringify(value) ?? ""));
  const out = { globals: {}, cleared: [], locals: {}, logs: [], failures: [], body: null };
  const globals = table(input.globals);
  const variables = table(input.variables);

  const client = {
    global: {
      set(name, value) {
        globals[name] = text(value);
        out.globals[name] = globals[name];
      },
      get: (name) => globals[name] ?? null,
      isEmpty: () => Object.keys(globals).length === 0,
      clear(name) {
        delete globals[name];
        delete out.globals[name];
        out.cleared.push(String(name));
      },
      clearAll() {
        Object.keys(globals).forEach((name) => client.global.clear(name));
      },
    },
    log: (...values) => out.logs.push(values.map(text).join(" ")),
    test(name, check) {
      try {
        check();
      } catch (error) {
        out.failures.push(name + ": " + (error?.message ?? error));
      }
    },
    assert(condition, message) {
      if (!condition) throw new Error(message || "assertion failed");
    },
  };

  const request = {
    variables: {
      set(name, value) {
        variables[name] = text(value);
        out.locals[name] = variables[name];
      },
      get: (name) => variables[name] ?? globals[name] ?? null,
    },
  };

  globalThis.client = client;
  globalThis.request = request;
  globalThis.console = { log: client.log, info: client.log, warn: client.log, error: client.log };

  if (input.response) {
    const headers = input.response.headers;
    const valuesOf = (name) => {
      const key = String(name).toLowerCase();
      return has(headers, key) ? headers[key] : [];
    };
    const [mimeType, ...parameters] = (valuesOf("content-type")[0] ?? "").split(";").map((part) => part.trim());
    const charset = parameters.find((part) => part.startsWith("charset="));
    let body = input.response.body;
    if (/json/i.test(mimeType)) {
      try {
        body = JSON.parse(body);
      } catch {
        // not valid JSON after all: leave it as text
      }
    }
    globalThis.response = {
      status: input.response.status,
      headers: { valueOf: (name) => valuesOf(name)[0] ?? null, valuesOf },
      contentType: { mimeType, charset: charset ? charset.slice("charset=".length) : null },
      get body() {
        return body;
      },
      // not in IntelliJ: assigning a new body changes what the response pane shows
      set body(value) {
        body = value;
        out.body = text(value);
      },
    };
  }

  Object.defineProperty(globalThis, "__collect", { value: () => JSON.stringify(out) });
})();
`;

const input = fs.readFileSync(0, "utf8");
const context = vm.createContext(Object.create(null), {
  codeGeneration: { strings: false, wasm: false },
  microtaskMode: "afterEvaluate",
});
context.__input = input;
vm.runInContext(bootstrap, context);

let error = null;
try {
  vm.runInContext(JSON.parse(input).script, context, { filename: "script", timeout: 3000 });
} catch (thrown) {
  const line = /script:(\d+)/.exec(String(thrown?.stack));
  error = String(thrown?.message ?? thrown) + (line ? " (line " + line[1] + " of the script)" : "");
}

// what was set before an error is still reported
const result = vm.runInContext("__collect()", context, { timeout: 1000 });
fs.writeSync(1, JSON.stringify({ result, error }));
// exit at once, so nothing the script left pending ever runs
process.exit(0);
