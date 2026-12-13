// Smoke test: extract the embedded wasm from web/receiver.html, instantiate it
// in Node, and exercise the receiver ABI (init, alloc/free, push, progress).
const fs = require("fs");
const path = require("path");

const html = fs.readFileSync(path.join(__dirname, "..", "web", "receiver.html"), "utf8");
const m = html.match(/const WASM_B64 = "([A-Za-z0-9+/=]+)"/);
if (!m) { console.error("FAIL: no WASM_B64 found in receiver.html"); process.exit(1); }

// Compare against the built wasm to prove the embedding is byte-exact.
const wasmFile = path.join(__dirname, "..", "core", "target", "wasm32-unknown-unknown", "release", "vqrlib_wasm.wasm");
if (fs.existsSync(wasmFile)) {
  const orig = fs.readFileSync(wasmFile);
  const decoded = Buffer.from(m[1], "base64");
  if (!orig.equals(decoded)) { console.error("FAIL: embedded wasm != built wasm"); process.exit(1); }
  console.log("OK   embedded wasm is byte-exact with the build (" + orig.length + " bytes)");
}

const bytes = Buffer.from(m[1], "base64");
WebAssembly.instantiate(bytes, {}).then(({ instance }) => {
  const w = instance.exports;
  const need = ["vqr_wasm_init", "vqr_wasm_alloc", "vqr_wasm_free", "vqr_wasm_push_gray",
                "vqr_wasm_progress", "vqr_wasm_is_complete", "vqr_wasm_data_ptr",
                "vqr_wasm_data_len", "vqr_wasm_filename_ptr", "vqr_wasm_filename_len",
                "vqr_wasm_reset", "vqr_wasm_last_error"];
  for (const f of need) if (typeof w[f] !== "function") { console.error("FAIL: missing export " + f); process.exit(1); }
  console.log("OK   all " + need.length + " exports present");

  if (w.vqr_wasm_init(0) !== 0) { console.error("FAIL: init"); process.exit(1); }
  if (w.vqr_wasm_progress() !== 0 || w.vqr_wasm_is_complete() !== 0) { console.error("FAIL: initial state"); process.exit(1); }

  // A blank 200x200 frame must be skipped (code 0), not crash.
  const cap = 200 * 200;
  const ptr = w.vqr_wasm_alloc(cap);
  new Uint8Array(w.memory.buffer, ptr, cap).fill(255);
  const code = w.vqr_wasm_push_gray(200, 200, ptr);
  if (code !== 0) { console.error("FAIL: blank frame code " + code); process.exit(1); }
  w.vqr_wasm_free(ptr, cap);
  console.log("OK   blank frame skipped cleanly (code 0)");

  // Bad scheme must error with a message.
  if (w.vqr_wasm_init(42) !== -1) { console.error("FAIL: bad scheme accepted"); process.exit(1); }
  const ep = w.vqr_wasm_last_error();
  if (!ep) { console.error("FAIL: no error string"); process.exit(1); }
  console.log("OK   bad scheme rejected with error string");

  w.vqr_wasm_reset();
  console.log("PASS");
}).catch((e) => { console.error("FAIL: instantiate: " + e.message); process.exit(1); });