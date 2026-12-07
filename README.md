# ESS TA deployment (Windows)

This deployment follows the reference project's Windows Servy + Caddy approach, adapted to this repository. One Servy service runs FastAPI, one runs the patrol report export worker, and one runs Caddy. Caddy serves the built React files and proxies `/api/*` and `/uploads/*` to FastAPI. The frontend uses `VITE_API_BASE_URL=same-origin`.

Only `deploy.ps1` is tracked as a PowerShell script. Like the reference deployer, it generates the service runner scripts inside `InstallRoot` during installation. Settings remain in `deploy.config.json`; credentials go in a gitignored `deploy.secrets.json` copied from the example.

## Required layout

Run `deploy.ps1` from the deployment repository. The script uses its parent folder for the frontend and backend checkouts. It clones the configured repositories there if missing, or fetches and fast-forwards clean checkouts on their configured branches. It stops if a checkout has local changes or a different remote. The Windows server needs PowerShell 5.1, administrator access, Git, Python, Node/npm, `robocopy`, and `servy-cli`. Python and npm are found from the server's PATH. The script downloads Caddy into `InstallRoot\caddy\caddy.exe` if absent, following the reference installer.

On a new server, clone only the deployment repository first: `git clone https://github.com/Posuza/at_deployment.git C:\ESS\source\at_deployment`, then run the script from that directory. It will clone the application repositories itself. The database is an external MySQL service and is never copied by this script.

The installed layout is:

```text
<InstallRoot>\backend\          FastAPI code, .venv, generated .env
<InstallRoot>\frontend\dist\    React build served by Caddy
<InstallRoot>\uploads\          Persistent attendance images
<InstallRoot>\exports\          Persistent report exports
<InstallRoot>\Caddyfile         Generated proxy configuration
<InstallRoot>\backup-...\       Previous backend and frontend after redeploy
```

The script writes the external MySQL connection settings into the generated backend `.env` and checks that the staged backend accepts MySQL and can connect before replacing the running app. It does not create the database or migrate its schema. Use a database/schema prepared for this application's backend; sharing the MySQL server does not imply sharing the Face application's database name.

## Configure and deploy

1. Edit `deploy.config.json` on the Windows server only if its defaults need changing. The `BackendRepo` and `FrontendRepo` values match this project's GitHub remotes on `main`. `CaddyPort` is the browser-facing port (`9092` by default); `BackendPort` is the server-local FastAPI port (`8212`). `CaddyAdminPort` defaults to 2022 and binds only to 127.0.0.1. `ApiPrefix` must be /api for Attendance. Choose free ports. `PublicOrigin` may stay `null`: the script asks for the URL users will open and suggests `http://<server-hostname>:9092`. Enter a reachable LAN URL or an HTTPS origin if the server is behind another proxy. The chosen origin is written into the generated backend `.env`. Service names are derived from `Environment` (`production` or `development`); Git cloning and updates are always enabled as in the reference.
2. Copy `deploy.secrets.example.json` to `deploy.secrets.json`. Enter the MySQL server host, port, database name, user, and password, and replace both random secret placeholders. SMTP fields can remain empty if email is unused. `deploy.secrets.json` is gitignored.
3. From an elevated PowerShell in `at_deployment`, inspect the plan, then deploy:

   ```powershell
   .\deploy.ps1 -DryRun
   .\deploy.ps1
   ```

   If execution policy blocks the script, use `powershell.exe -ExecutionPolicy Bypass -File .\deploy.ps1`.

The script copies source to a staging folder, generates `backend/.env` with MySQL credentials and the server's `FRONTEND_ORIGIN` and `FRONTEND_URL`, generates `frontend/.env.production` with `VITE_API_BASE_URL=same-origin`, installs Python and npm dependencies, checks the MySQL connection, builds the frontend, validates Caddy, stops existing services, swaps in the new code, and checks `/health` and `/api/health`. The backend binds to `127.0.0.1` **on the server**; browsers reach it through Caddy at `PublicOrigin`. On a swap or health failure the script restores the previous backend, frontend, and Caddyfile. It keeps the previous code in a dated backup folder after success. Back up the external database and local uploads separately.

## Verify

```powershell
Get-Service ess-ta-backend, ess-ta-report-worker, ess-ta-caddy
Invoke-WebRequest http://127.0.0.1:8212/health
Invoke-WebRequest http://127.0.0.1:9092/api/health
```

If `PublicOrigin` uses a domain or an upstream HTTPS proxy, check it from a user browser too. The backend binds only to `127.0.0.1`; only Caddy needs an external port. Do not point Caddy at `/api` using a path rewrite, because FastAPI already includes `/api` in its routes.

## Differences from the reference

The reference includes a separate frontend service and an EssAuth SDK service. This app has no separate SDK deployment; Caddy serves the frontend files directly. Both deployments use an external MySQL service, with separate application credentials and database names as configured in their own secrets files.

This deployment therefore has no `FrontendPort` or `SdkPort`. Caddy's admin API is disabled in the generated Caddyfile, so it has no `CaddyAdminPort` setting. The app's API path is fixed at `/api`, so no `ApiPrefix` setting is needed.

**Backend compatibility:** The current GitHub `main` backend accepts MySQL connection settings. Uncommitted local backend changes include a SQLite-only database guard and SQLite-specific schedule paths. Publishing those changes without porting them to MySQL will make this MySQL deployment fail or leave features unavailable. The deployer checks the connection and stops before swapping the running app when the guard is present; it cannot prove every application query is MySQL-compatible.

Check the admin endpoint locally: `Invoke-WebRequest http://127.0.0.1:2022/config/ -UseBasicParsing`. Do not expose the Caddy admin port to the LAN. Git synchronization is built into the script; no GitSync flag is required.

## Attendance image storage

`MediaStoragePath` defaults in the supplied configuration to `C:\ESS\ess_ta\at_image`. The deployer creates a Windows directory junction `InstallRoot\uploads` pointing to this persistent folder. The uploaded backend uses project-root `uploads` for writes, static serving and report resolution; existing `/uploads/...` URLs remain unchanged. If an old root uploads directory exists and the target does not, it is renamed on the same volume while services are stopped. If both directories exist, or legacy backend/uploads contains files, deployment stops for manual reconciliation. Back up images independently. Do not delete the junction target during cleanup. Set a different absolute MediaStoragePath before first deployment if desired. Windows integration tests remain required.
