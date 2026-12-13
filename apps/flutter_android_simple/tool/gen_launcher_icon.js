// Generates the VQR launcher icon (adaptive vector): a smartphone with a QR
// code on its screen. Run from the app root:
//   node tool/gen_launcher_icon.js
// Outputs:
//   android/app/src/main/res/drawable/ic_launcher_foreground.xml
//   android/app/src/main/res/drawable/ic_launcher_background.xml
//   android/app/src/main/res/mipmap-anydpi-v26/ic_launcher.xml
//   android/app/src/main/res/mipmap-anydpi-v26/ic_launcher_round.xml
const fs = require('fs');
const path = require('path');

const RES = path.join(__dirname, '..', 'android', 'app', 'src', 'main', 'res');

// ---- palette -------------------------------------------------------------
const BODY = '#1E293B'; // phone body (slate-800)
const SCREEN = '#FFFFFF';
const QR = '#0F172A'; // QR modules (near-black)
const DETAIL = '#64748B'; // speaker / home bar
const TRACK = '#E2E8F0'; // progress track
const FILL = '#0EA5E9'; // progress fill (sky)

// ---- helpers -------------------------------------------------------------
function roundedRect(x, y, w, h, r) {
  return (
    `M${x + r},${y}H${x + w - r}A${r},${r} 0 0 1 ${x + w},${y + r}` +
    `V${y + h - r}A${r},${r} 0 0 1 ${x + w - r},${y + h}` +
    `H${x + r}A${r},${r} 0 0 1 ${x},${y + h - r}` +
    `V${y + r}A${r},${r} 0 0 1 ${x + r},${y}Z`
  );
}

// Deterministic pseudo-random (LCG) so the icon is reproducible.
let seed = 20240617;
function rnd() {
  seed = (seed * 1103515245 + 12345) & 0x7fffffff;
  return seed / 0x7fffffff;
}

// ---- QR pattern (15x15 modules, 2 px each) --------------------------------
const N = 15; // modules per side
const MOD = 2; // px per module
const QX = 39; // QR area origin x (screen is 35..73 -> centered)
const QY = 26;

// dark[y][x] matrix
const dark = Array.from({ length: N }, () => Array(N).fill(false));

// Finder patterns (7x7) at top-left, top-right, bottom-left: dark ring,
// white moat, dark 3x3 core. Everything else inside stays white (screen).
function finder(ox, oy) {
  for (let y = 0; y < 7; y++) {
    for (let x = 0; x < 7; x++) {
      const ring = x === 0 || x === 6 || y === 0 || y === 6;
      const core = x >= 2 && x <= 4 && y >= 2 && y <= 4;
      dark[oy + y][ox + x] = ring || core;
    }
  }
}
finder(0, 0);
finder(8, 0);
finder(0, 8);

// Alignment pattern (5x5) bottom-right: ring + core.
for (let y = 0; y < 5; y++) {
  for (let x = 0; x < 5; x++) {
    const ring = x === 0 || x === 4 || y === 0 || y === 4;
    dark[10 + y][10 + x] = ring || (x === 2 && y === 2);
  }
}

// Timing patterns (alternating) between the finders.
for (let i = 8; i < N - 2; i++) {
  dark[6][i] = i % 2 === 0;
  dark[i][6] = i % 2 === 0;
}

// Data modules: pseudo-random ~45% fill, skipping finder/alignment zones.
function inFinderZone(x, y) {
  return (
    (x < 8 && y < 8) || (x >= N - 8 && y < 8) || (x < 8 && y >= N - 8)
  );
}
for (let y = 0; y < N; y++) {
  for (let x = 0; x < N; x++) {
    if (dark[y][x] || inFinderZone(x, y)) continue;
    if (x >= 9 && y >= 9) continue; // alignment zone already set
    if (x === 6 || y === 6) continue; // timing row/col already set
    dark[y][x] = rnd() < 0.45;
  }
}

// One path with a sub-path per dark module.
let qrPath = '';
for (let y = 0; y < N; y++) {
  for (let x = 0; x < N; x++) {
    if (!dark[y][x]) continue;
    qrPath += `M${QX + x * MOD},${QY + y * MOD}h${MOD}v${MOD}h-${MOD}z`;
  }
}

// ---- phone chrome ----------------------------------------------------------
const body = roundedRect(32, 10, 44, 88, 7);
const screen = roundedRect(35, 17, 38, 70, 4);
const speaker = roundedRect(48, 13, 12, 1.6, 0.8);
const home = roundedRect(48, 92, 12, 1.6, 0.8);
const track = roundedRect(43, 63, 22, 2.6, 1.3);
const fill = roundedRect(43, 63, 14, 2.6, 1.3);

const foreground = `<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="108dp"
    android:height="108dp"
    android:viewportWidth="108"
    android:viewportHeight="108">
    <!-- phone body -->
    <path android:fillColor="${BODY}" android:pathData="${body}"/>
    <!-- screen -->
    <path android:fillColor="${SCREEN}" android:pathData="${screen}"/>
    <!-- speaker + home bar -->
    <path android:fillColor="${DETAIL}" android:pathData="${speaker}${home}"/>
    <!-- QR code on the screen -->
    <path android:fillColor="${QR}" android:pathData="${qrPath}"/>
    <!-- transfer progress accent under the QR -->
    <path android:fillColor="${TRACK}" android:pathData="${track}"/>
    <path android:fillColor="${FILL}" android:pathData="${fill}"/>
</vector>
`;

const background = `<vector xmlns:android="http://schemas.android.com/apk/res/android"
    android:width="108dp"
    android:height="108dp"
    android:viewportWidth="108"
    android:viewportHeight="108">
    <path android:pathData="M0,0h108v108h-108z">
        <aapt:attr xmlns:aapt="http://schemas.android.com/aapt" name="android:fillColor">
            <gradient
                android:startX="0" android:startY="0"
                android:endX="108" android:endY="108"
                android:type="linear">
                <item android:offset="0" android:color="#4F46E5"/>
                <item android:offset="1" android:color="#312E81"/>
            </gradient>
        </aapt:attr>
    </path>
</vector>
`;

const adaptive = `<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@drawable/ic_launcher_background"/>
    <foreground android:drawable="@drawable/ic_launcher_foreground"/>
    <monochrome android:drawable="@drawable/ic_launcher_foreground"/>
</adaptive-icon>
`;

fs.mkdirSync(path.join(RES, 'mipmap-anydpi-v26'), { recursive: true });
fs.writeFileSync(path.join(RES, 'drawable', 'ic_launcher_foreground.xml'), foreground);
fs.writeFileSync(path.join(RES, 'drawable', 'ic_launcher_background.xml'), background);
fs.writeFileSync(path.join(RES, 'mipmap-anydpi-v26', 'ic_launcher.xml'), adaptive);
fs.writeFileSync(path.join(RES, 'mipmap-anydpi-v26', 'ic_launcher_round.xml'), adaptive);
console.log('icon written:', path.join(RES, 'mipmap-anydpi-v26', 'ic_launcher.xml'));