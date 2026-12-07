# ESS TA deployment (Windows)

This deployment follows the reference project's Windows Servy + Caddy approach, adapted to this repository. One Servy service runs FastAPI, one runs the patrol report export worker, and one runs Caddy. Caddy serves the built React files and proxies `/api/*` and `/uploads/*` to FastAPI. The frontend uses `VITE_API_BASE_URL=same-origin`.

Only `deploy.ps1` is tracked as a PowerShell script. Like the reference deployer, it generates the service runner scripts inside `InstallRoot` during installation. Settings remain in `deploy.config.json`; credentials go in a gitignored `deploy.secrets.json` copied from the example.

## Required layout

Run `deploy.ps1` from the deployment repository. The script uses its parent folder for the frontend and backend checkouts; this path is derived automatically and is no longer in the config. With `GitSync: true`, it clones the configured repositories there if missing, or fetches and fast-forwards clean checkouts on their configured branches. It stops if a checkout has local changes or a different remote. Put `database/guts_ess_final.db` beside the repositories before the first deployment. The Windows server needs PowerShell 5.1, administrator access, Git, Python, Node/npm, `robocopy`, `servy-cli`, and a Caddy executable. Python and npm are found from the server's PATH, like the reference installer. Set `CaddyExe` to its actual path. The script does not download prerequisites.

On a new server, clone only the deployment repository first: `git clone https://github.com/Posuza/at_deployment.git C:\ESS\source\at_deployment`. Copy the SQLite database to `C:\ESS\source\database\guts_ess_final.db`, then run the script from `C:\ESS\source\at_deployment`. It will clone the application repositories itself.

The installed layout is:

```text
<InstallRoot>\backend\          FastAPI code, .venv, generated .env
<InstallRoot>\frontend\dist\    React build served by Caddy
<InstallRoot>\database\         Persistent SQLite database
<InstallRoot>\uploads\          Persistent attendance images
<InstallRoot>\exports\          Persistent report exports
<InstallRoot>\Caddyfile         Generated proxy configuration
<InstallRoot>\backup-...\       Previous backend and frontend after redeploy
```

The backend currently **requires SQLite** and resolves its database as `backend/../database/guts_ess_final.db`. The deployment copies `DatabaseSource` using SQLite's backup API only when the installed database is absent. Later deploys preserve the installed database and uploads. Apply required schema migrations to a backup of the installed database before deploying backend code that needs them. The script does not migrate data.

## Configure and deploy

1. Edit `deploy.config.json` on the Windows server only if its defaults need changing. The `BackendRepo` and `FrontendRepo` values match this project's GitHub remotes on `main`. Set `CaddyExe` to the installed Caddy path and choose free ports. `PublicOrigin` may stay `null`: the script asks for the URL users will open and suggests `http://<server-hostname>:9092`. Enter a reachable LAN URL or an HTTPS origin if the server is behind another proxy. The chosen origin is written into the generated backend `.env`. Set `GitSync` to `false` to deploy an existing local source checkout without Git operations.
2. Copy `deploy.secrets.example.json` to `deploy.secrets.json`. Replace both random secret placeholders. SMTP fields can remain empty if email is unused. `deploy.secrets.json` is gitignored.
3. From an elevated PowerShell in `at_deployment`, inspect the plan, then deploy:

   ```powershell
   .\deploy.ps1 -DryRun
   .\deploy.ps1
   ```

   If execution policy blocks the script, use `powershell.exe -ExecutionPolicy Bypass -File .\deploy.ps1`.

The script copies source to a staging folder, generates `backend/.env` with the server's `FRONTEND_ORIGIN` and `FRONTEND_URL`, generates `frontend/.env.production` with `VITE_API_BASE_URL=same-origin`, installs Python and npm dependencies, builds the frontend, validates Caddy, stops existing services, swaps in the new code, and checks `/health` and `/api/health`. The backend binds to `127.0.0.1` **on the server**; browsers reach it through Caddy at `PublicOrigin`. On a swap or health failure the script restores the previous backend, frontend, and Caddyfile. It keeps the previous code in a dated backup folder after success. Keep your own database and uploads backups separately.

## Verify

```powershell
Get-Service ess-ta-backend, ess-ta-report-worker, ess-ta-caddy
Invoke-WebRequest http://127.0.0.1:8212/health
Invoke-WebRequest http://127.0.0.1:9092/api/health
```

If `PublicOrigin` uses a domain or an upstream HTTPS proxy, check it from a user browser too. The backend binds only to `127.0.0.1`; only Caddy needs an external port. Do not point Caddy at `/api` using a path rewrite, because FastAPI already includes `/api` in its routes.

## Differences from the reference

The reference includes a separate frontend service and an EssAuth SDK service. This app has no separate SDK deployment; Caddy serves the frontend files directly. The reference uses MySQL credentials, while this backend's current configuration enforces SQLite and has a fixed sibling database path. The deployment therefore preserves that database and the sibling uploads folder instead of generating MySQL settings.
