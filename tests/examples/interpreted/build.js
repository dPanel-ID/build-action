// Test case: an interpreted build that writes its output to dist/.
const fs = require("fs");
fs.mkdirSync("dist", { recursive: true });
fs.writeFileSync("dist/index.html", "<!doctype html><title>dPanel build test</title><p>built</p>\n");
fs.writeFileSync("dist/build.json", JSON.stringify({
  node: process.version,
  target_arch: process.env.DPANEL_TARGET_ARCH,
  greeting: process.env.GREETING,
}) + "\n");
console.log("built dist/ with node " + process.version);
