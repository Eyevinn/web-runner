# web-runner

Docker container that clones a GitHub repository containing a NodeJS web application. Build and runs the NodeJS application. Available as an open web service in [Eyevinn Open Source Cloud](https://docs.osaas.io/osaas.wiki/Service%3A-Web-Runner.html).

---
<div align="center">

## Quick Demo: Open Source Cloud

Run this service in the cloud with a single click.

[![Badge OSC](https://img.shields.io/badge/Try%20it%20out!-1E3A8A?style=for-the-badge&logo=data:image/svg+xml;base64,PHN2ZyB3aWR0aD0iMjQiIGhlaWdodD0iMjQiIHZpZXdCb3g9IjAgMCAyNCAyNCIgZmlsbD0ibm9uZSIgeG1sbnM9Imh0dHA6Ly93d3cudzMub3JnLzIwMDAvc3ZnIj4KPGNpcmNsZSBjeD0iMTIiIGN5PSIxMiIgcj0iMTIiIGZpbGw9InVybCgjcGFpbnQwX2xpbmVhcl8yODIxXzMxNjcyKSIvPgo8Y2lyY2xlIGN4PSIxMiIgY3k9IjEyIiByPSI3IiBzdHJva2U9ImJsYWNrIiBzdHJva2Utd2lkdGg9IjIiLz4KPGRlZnM+CjxsaW5lYXJHcmFkaWVudCBpZD0icGFpbnQwX2xpbmVhcl8yODIxXzMxNjcyIiB4MT0iMTIiIHkxPSIwIiB4Mj0iMTIiIHkyPSIyNCIgZ3JhZGllbnRVbml0cz0idXNlclNwYWNlT25Vc2UiPgo8c3RvcCBzdG9wLWNvbG9yPSIjQzE4M0ZGIi8+CjxzdG9wIG9mZnNldD0iMSIgc3RvcC1jb2xvcj0iIzREQzlGRiIvPgo8L2xpbmVhckdyYWRpZW50Pgo8L2RlZnM+Cjwvc3ZnPgo=)](https://www.liivo.ai/service/eyevinn-web-runner.html)

</div>

---

## Usage

Build container image:

```
% docker build -t web-runner:local .
```

### Source code on GitHub

Run container providing a GitHub url and token:

```
% docker run --rm \
  -e GITHUB_URL=https://github.com/<org>/<repo>/ \
  -e GITHUB_TOKEN=<token> \
  -p 8080:8080 web-runner:local
```

The web application is now available at http://localhost:8080

To run a branch or tag other than the default one, add it as a URL fragment: `SOURCE_URL=https://github.com/<org>/<repo>#<branch-or-tag>`. To run an exact commit, set `GIT_COMMIT_SHA`, which takes precedence over the fragment. If the requested branch, tag or commit cannot be checked out, nothing is installed or started: the log has an `ERROR` line naming it, `/healthz` answers 500 `{"status":"build-failed"}` and other paths answer 503 with the error page.

### Source code on S3 bucket

Source code can be packaged into a zip file and uploaded to an S3 bucket. To create the zip file go to the projects directory and run.

```
% zip -r ../my-app.zip ./
```

Copy this file to the S3 bucket and then run container providing S3 URL and access credentials. In this example an S3 bucket on a MinIO server in OSC

```
% docker run --rm \
  -e SOURCE_URL=s3://code/my-app.zip \
  -e S3_ENDPOINT_URL=https://eyevinnlab-birme.minio-minio.auto.prod.osaas.io \
  -e AWS_ACCESS_KEY_ID=<username> \
  -e AWS_SECRET_ACCESS_KEY=<password> \
  -p 8080:8080 web-runner:local
```

The web application is now available at http://localhost:8080

### Source directory

With a git URL or a `.zip` file on S3, every container start empties the source directory and fetches the source again, so files the app writes there do not survive a restart.

## Environment Variables

| Variable | Required | Description |
|---|---|---|
| `GITHUB_URL` | Yes* | HTTPS URL to the GitHub repository to clone. Deprecated alias for `SOURCE_URL`. |
| `SOURCE_URL` | Yes* | URL to the source code. Accepts HTTPS git URLs (any host) or `s3://bucket/path.zip`. |
| `GIT_COMMIT_SHA` | No | Exact commit to check out. The start fails if it cannot be checked out. |
| `GIT_TOKEN` | No | Personal access token for cloning private repositories. Preferred over `GITHUB_TOKEN`. |
| `GITHUB_TOKEN` | No | Alias for `GIT_TOKEN` (kept for backward compatibility). |
| `OSC_ACCESS_TOKEN` | No | Service access token issued by Eyevinn OSC. Required when `CONFIG_SVC` is set to load environment variables from the Application Config Service. |
| `CONFIG_API_KEY` | No | API key for encrypted parameter store. When set alongside `OSC_ACCESS_TOKEN` and `CONFIG_SVC`, secret parameters are decrypted before being injected as environment variables. |
| `CONFIG_SVC` | No | Name of the Application Config Service parameter store to load environment variables from. |
| `OSC_ENV` | No | OSC environment (`prod`, `stage`, `dev`). Defaults to `prod`. Affects which token and config service endpoints are used. |
| `OSC_HOSTNAME` | No | Public hostname of the running container. Used to set `APP_URL` and `AUTH_URL` automatically when those variables are not explicitly set. |
| `SUB_PATH` | No | Relative path within the cloned repository to use as the working directory (for monorepos). |
| `APP_URL` | No | Override for the application base URL. Defaults to `https://$OSC_HOSTNAME` when `OSC_HOSTNAME` is set. |
| `AUTH_URL` | No | Override for the authentication endpoint URL. Defaults to `https://$OSC_HOSTNAME/api/auth`. |
| `AUTH_PATH` | No | Path suffix appended to `OSC_HOSTNAME` to form `AUTH_URL`. Used when the auth endpoint is not at `/api/auth`. |
| `S3_ENDPOINT_URL` | No | Custom S3-compatible endpoint URL (e.g. MinIO). Required when `SOURCE_URL` points to a non-AWS S3 bucket. |
| `AWS_ACCESS_KEY_ID` | No | Access key ID for S3 source downloads. |
| `AWS_SECRET_ACCESS_KEY` | No | Secret access key for S3 source downloads. |

\* Either `GITHUB_URL` or `SOURCE_URL` must be set.

### Environment Variables at Build Time

Environment variables from the Application Config Service are loaded **before** `npm install` and `npm run build`. This means they are available at both build time and runtime.

For frameworks like Next.js that require environment variables during the build step (e.g. `NEXT_PUBLIC_*`), set them in your Application Config Service parameter store and they will be embedded in the build output automatically.

### Private npm dependencies

Dependency installation (`npm install`) runs in `docker-entrypoint.sh` at container start, after Application Config Service values have been exported into the environment. This means private npm packages already work with no extra runner support: commit an `.npmrc` with a registry-scoped token, and provide the token value via the Application Config Service (as a secret parameter) or via env vars for local `docker run` usage.

```
//registry.npmjs.org/:_authToken=${NPM_TOKEN}
```

or for GitHub Packages:

```
@myscope:registry=https://npm.pkg.github.com/
//npm.pkg.github.com/:_authToken=${NPM_TOKEN}
```

Notes:

- Tokens must be registry-scoped (`//host/path/:_authToken=`); a bare unscoped token is invalid.
- An unresolved `${VAR}` is not treated as an error by npm, it's passed through literally and the registry will reject it as an auth failure (401), not a "missing variable" error. Double check the name matches the parameter/env var exactly.
- Only `npm install` is run against `package-lock.json`; pnpm/yarn-specific auth files are not read, use npm's `.npmrc` syntax regardless of your local package manager.
- With `SUB_PATH` set, place `.npmrc` inside the sub-path directory, since that's where `npm install` runs. The runner also writes config values to `.env.osc` in that directory, but that file is not consulted by npm.

### Node version and package manager detection

The container defaults to Node.js 24 and `npm`, but honors two standard fields in the deployed app's `package.json`:

- **`engines.node`** — if the declared major version differs from the image default, the container switches to a bundled alternate Node major (18, 20, or 22) before installing and building. If the requested major isn't bundled, or the field can't be parsed, the image default is used.
- **`packageManager`** (the [Corepack](https://nodejs.org/api/corepack.html) field, e.g. `"pnpm@9.12.0"` or `"yarn@4.5.0"`) — when present, `pnpm` or `yarn` is used for install/build/start instead of `npm`. When absent, behavior is unchanged: `npm install --include=dev` and `npm run build`/`build:app` as before.

### Public commit information

The runner records the deployed commit in `/usercontent/.commit-info.json`, and publishes a copy in two places that need no authentication: `GET /__osc/commit-info` while the loading or error page is served, and `public/__osc/commit-info.json` in the app directory after a successful build.

What the public route and file return depends on how the source was cloned:

- **Without a credential**: `sha`, `shortSha`, `message`, `author`, `date` and `recentCommits`.
- **With a credential** (`GIT_TOKEN` or `GITHUB_TOKEN` set, or credentials in `SOURCE_URL`): only `sha` and `shortSha`. This applies to a public repository cloned with a token too.

To publish the full information for a source cloned with a credential, opt in from the app's `package.json` (the one in the `SUB_PATH` directory if `SUB_PATH` is set, otherwise the repository root):

```json
{
  "osc": {
    "publicCommitInfo": true
  }
}
```

The file `/usercontent/.commit-info.json` always holds the full information.

### Signal handling / graceful shutdown

When the container is stopped (restart, redeploy, scale down) the platform sends `SIGTERM` and, if the container is still running after the grace period (30 seconds by default on Open Source Cloud), `SIGKILL`.

The image runs [tini](https://github.com/krallin/tini) as PID 1 in front of `docker-entrypoint.sh`. The entrypoint starts your app as the `node` user in its own process group and, on `SIGTERM` or `SIGINT`, sends `SIGTERM` once to the server process itself (the process in the group that has no child processes), not to the `npm`, `yarn` or `pnpm` wrapper in front of it. It then waits for the app to exit and exits with the app's exit status. So `npm start`, `yarn start`, `pnpm start` and a custom `CMD` all behave the same: **handle `SIGTERM` in your app** (stop accepting connections, finish in-flight requests, close database connections, exit) and finish within the grace period.

```javascript
process.on('SIGTERM', () => server.close(() => process.exit(0)));
```

A restart during the clone/install/build phase stops that phase at once, and the loading/error page server exits on `SIGTERM` too. An app that exits on its own with a non-zero status (a crash, no signal involved) still ends in the error page as before.

## Contributing

See [CONTRIBUTING](CONTRIBUTING.md)

## License

This project is licensed under the MIT License, see [LICENSE](LICENSE).

# Support

Join our [community on Slack](http://slack.streamingtech.se) where you can post any questions regarding any of our open source projects. Eyevinn's consulting business can also offer you:

- Further development of this component
- Customization and integration of this component into your platform
- Support and maintenance agreement

Contact [sales@eyevinn.se](mailto:sales@eyevinn.se) if you are interested.

# About Eyevinn Technology

[Eyevinn Technology](https://www.eyevinntechnology.se) is an independent consultant firm specialized in video and streaming. Independent in a way that we are not commercially tied to any platform or technology vendor. As our way to innovate and push the industry forward we develop proof-of-concepts and tools. The things we learn and the code we write we share with the industry in [blogs](https://dev.to/video) and by open sourcing the code we have written.

Want to know more about Eyevinn and how it is to work here. Contact us at work@eyevinn.se!
