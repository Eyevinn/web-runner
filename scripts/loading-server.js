const http = require("http");
const fs = require("fs");
const path = require("path");

const file = process.argv[2] || "loading-page.html";
const buildStatus = process.argv[3] || "building";
const html = fs.readFileSync(path.join(__dirname, file));
// "full" only for a source cloned without a credential; anything else publishes
// just the hashes unless the app opts in.
const commitInfoVisibility = process.env.OSC_COMMIT_INFO_VISIBILITY;
const port = process.env.PORT || 8080;
const { O_RDONLY, O_NOFOLLOW, O_NONBLOCK } = fs.constants;

// Reads a file only if the name is a regular file. The checks are made on the
// opened descriptor, and O_NONBLOCK keeps the open from waiting on a FIFO.
function readRegularFile(name) {
  const fd = fs.openSync(name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
  try {
    if (!fs.fstatSync(fd).isFile()) {
      throw new Error("not a regular file");
    }
    return fs.readFileSync(fd, "utf8");
  } finally {
    fs.closeSync(fd);
  }
}

// True if the app's package.json has "osc": {"publicCommitInfo": true}.
function publicCommitInfoOptedIn() {
  try {
    const dir = path.join("/usercontent", process.env.SUB_PATH || "");
    const pkg = JSON.parse(readRegularFile(path.join(dir, "package.json")));
    return pkg.osc.publicCommitInfo === true;
  } catch {
    return false;
  }
}

function publicCommitInfo() {
  const info = readRegularFile("/usercontent/.commit-info.json");
  if (commitInfoVisibility === "full" || publicCommitInfoOptedIn()) {
    return info;
  }
  const { sha, shortSha } = JSON.parse(info);
  return JSON.stringify({ sha, shortSha });
}

const server = http
  .createServer((req, res) => {
    if (req.url === "/__osc/commit-info") {
      try {
        const info = publicCommitInfo();
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(info);
      } catch {
        res.writeHead(404, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: "no commit info available" }));
      }
      return;
    }
    if (req.url === "/healthz") {
      if (buildStatus === "failed") {
        res.writeHead(500, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ status: "build-failed" }));
      } else {
        res.writeHead(503, { "Content-Type": "text/plain" });
        res.end("Building");
      }
      return;
    }
    const statusCode = buildStatus === "failed" || buildStatus === "building" ? 503 : 200;
    res.writeHead(statusCode, {
      "Content-Type": "text/html",
      "Cache-Control": "no-cache",
    });
    res.end(html);
  })
  .listen(port, () => {
    console.log(`Loading page server listening on port ${port} (status: ${buildStatus})`);
  });

// Exit promptly on SIGTERM/SIGINT so a restart of a building or failed app does
// not wait out the platform's grace period (this process can be the container's
// main process in the failed state, where Node has no default handler for
// PID 1).
for (const signal of ["SIGTERM", "SIGINT"]) {
  process.on(signal, () => {
    server.close(() => process.exit(0));
    setTimeout(() => process.exit(0), 1000).unref();
  });
}
