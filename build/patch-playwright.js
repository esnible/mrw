// Build-time patch for the image's global copy of Playwright, run in the
// Dockerfile's node stage:
//   node patch-playwright.js PLAYWRIGHT_PACKAGE_DIR BROWSERS_DIR
//
// Playwright looks for browsers in $PLAYWRIGHT_BROWSERS_PATH, or else in
// ~/.cache/ms-playwright. This changes that default to the browsers baked
// into the image (BROWSERS_DIR), so Playwright works where the image's ENV
// isn't applied and nothing has set up the home. PLAYWRIGHT_BROWSERS_PATH
// (which the image's ENV sets) still takes precedence. Copies of Playwright
// that projects install aren't affected.
//
// Fails, and so fails the build, if Playwright's code no longer has exactly
// one function to change, or if the result doesn't take effect.
"use strict";
const fs = require("fs");
const path = require("path");
const { execFileSync } = require("child_process");

const [pkgDir, browsersDir] = process.argv.slice(2);
if (!pkgDir || !browsersDir) {
  console.error("usage: node patch-playwright.js PLAYWRIGHT_PACKAGE_DIR BROWSERS_DIR");
  process.exit(2);
}
const coreDir = path.dirname(require.resolve("playwright-core/package.json", { paths: [pkgDir] }));
const file = path.join(coreDir, "lib", "coreBundle.js");
const source = fs.readFileSync(file, "utf8");

const pattern = /(function defaultRegistryDirectory\(\) \{\s*return )[^;]+;/g;
const matches = source.match(pattern) || [];
if (matches.length !== 1) {
  console.error(`patch-playwright: expected 1 defaultRegistryDirectory() in ${file}, found ${matches.length}`);
  process.exit(1);
}
fs.writeFileSync(file, source.replace(pattern, `$1${JSON.stringify(browsersDir)};`));

// Check with an empty environment, as a runtime without the image's ENV would run it.
const check = `
  const p = require(${JSON.stringify(pkgDir)}).chromium.executablePath();
  if (!p.startsWith(${JSON.stringify(browsersDir + "/")})) { console.error("executablePath is " + p); process.exit(1); }
`;
execFileSync(process.execPath, ["-e", check], { env: {}, stdio: "inherit" });
console.log(`patch-playwright: default browsers directory is now ${browsersDir}`);
