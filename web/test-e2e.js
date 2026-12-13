// End-to-end test: feed real QR frames (dumped by the Rust sender via
// `cargo run -p vqrlib-wasm --example dump_frames`) through the wasm embedded
// in web/receiver.html, exactly like the browser page does.
const fs = require("fs");
const path = require("path");

const html = fs.readFileSync(path.join(__dirname, "receiver.html"), "utf8");
const m = html.match(/const WASM_B64 = "([A-Za-z0-9+/=]+)"/);
if (!m) { console.error("FAIL: no WASM_B64 in receiver.html"); process.exit(1); }

const framesFile = path.join(__dirname, "frames.bin");
if (!fs.existsSync(framesFile)) {
  console.error("SKIP: frames.bin missing (cargo run -p vqrlib-wasm --example dump_frames)");
  process.exit(2);
}

WebAssembly.instantiate(Buffer.from(m[1], "base64"), {}).then(({ instance }) => {
  const w = instance.exports;
  if (w.vqr_wasm_init(0) !== 0) { console.error("FAIL: init"); process.exit(1); }

  const buf = fs.readFileSync(framesFile);
  let off = 0;
  const u32 = () => { const v = buf.readUInt32LE(off); off += 4; return v; };
  const payloadLen = u32();
  const expected = buf.subarray(off, off + payloadLen);
  off += payloadLen;
  const nameLen = u32();
  const expectedName = nameLen > 0 ? buf.subarray(off, off + nameLen).toString("utf8") : null;
  off += nameLen;

  let done = false, frames = 0;
  while (off + 12 <= buf.length && !done) {
    const width = u32(), height = u32(), len = u32();
    const data = buf.subarray(off, off + len); off += len;
    const cap = width * height;
    const ptr = w.vqr_wasm_alloc(cap);
    new Uint8Array(w.memory.buffer, ptr, cap).set(data);
    const code = w.vqr_wasm_push_gray(width, height, ptr);
    w.vqr_wasm_free(ptr, cap);
    frames++;
    if (code < 0) { console.error("FAIL: push error"); process.exit(1); }
    if (code === 2) done = true;
  }

  if (!done) { console.error("FAIL: transfer never completed"); process.exit(1); }
  const gotLen = w.vqr_wasm_data_len();
  const ptr = w.vqr_wasm_data_ptr();
  const got = Buffer.from(w.memory.buffer, ptr, gotLen);
  if (!got.equals(expected)) {
    console.error("FAIL: payload mismatch (" + got.length + " vs " + expected.length + " bytes)");
    process.exit(1);
  }
  // Sender-suggested filename must survive the wire (0/null when none encoded).
  const gotNameLen = w.vqr_wasm_filename_len();
  const gotNamePtr = w.vqr_wasm_filename_ptr();
  const gotName = gotNameLen > 0 && gotNamePtr !== 0
    ? Buffer.from(w.memory.buffer, gotNamePtr, gotNameLen).toString("utf8") : null;
  if (gotName !== expectedName) {
    console.error("FAIL: filename mismatch (got " + JSON.stringify(gotName)
      + ", expected " + JSON.stringify(expectedName) + ")");
    process.exit(1);
  }
  console.log("PASS: " + frames + " frames, payload matches (" + gotLen + " bytes)"
    + (gotName ? ", filename '" + gotName + "'" : "") + ": " + got.toString());
}).catch((e) => { console.error("FAIL: " + e.message); process.exit(1); });