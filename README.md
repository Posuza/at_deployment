# ESS Attendance Windows deployment

Three Servy services: frontend (Node static SPA server), backend (FastAPI), Caddy. Ports: frontend 3212, backend 8212, Caddy HTTP 9092, Caddy admin 2022. All except Caddy HTTP bind to loopback. API and uploads requests are forwarded unchanged to FastAPI. Frontend uses VITE_API_BASE_URL=same-origin; use the Caddy URL in browsers.

Prerequisites: elevated Windows PowerShell 5.1, Git, Python, Node/npm, Servy CLI, internet for dependencies and Caddy download, prepared external MySQL schema. The script clones/fast-forwards clean source checkouts in the parent directory. No GitSync option. Set FrontendPublicUrl or enter it at deployment. For development use a separate install root, storage path, database and ports.

Copy deploy.secrets.example.json to deploy.secrets.json only if it does not exist. Fill in database credentials and unique random keys; keep existing keys on upgrades. SMTP credentials are optional if unused. No frontend credentials are required. Never commit secrets. Back up the database and images before deployment.

```powershell
.\deploy.ps1 -DryRun
.\deploy.ps1
.\deploy.ps1 -Status
```

Persistent images: InstallRoot\uploads is a junction to MediaStoragePath (default InstallRoot\at_image); existing /uploads URLs remain unchanged. Existing conflicting directories require manual reconciliation. Exports remain in InstallRoot\exports. Runtime logs are in InstallRoot\logs\frontend and InstallRoot\logs\backend. The installer builds the candidate before stopping services, recreates Python venv at the final path, backs up the unified script, runtime configuration and app folders, and attempts rollback on failure. Existing unified service registrations are retained. Legacy four-runner registrations are rejected before deployment; back up data, stop and unregister the old ESS TA services with Servy, and archive the old runner files outside InstallRoot before switching. Do not remove application folders or images. DryRun is a plan, not a runtime test or port availability check.

The initial Windows/Servy SQLite integration passed; the new version-management workflow requires its own validation. Production MySQL integration must be verified separately. The uploaded local backend may differ from the GitHub main branch. No database migration is performed.

## Unified service entry point

The installer copies itself to InstallRoot\deploy.ps1 and writes a non-secret runtime.config.json. Servy starts the same installed script with -Mode Frontend, Backend or Caddy. Run deployment and status commands from the source deployment directory. The generated Node server and Caddyfile are still required application files, not extra PowerShell runners.

## Deployment menu and release versions

Run `.\deploy.ps1` to open the menu. Choose initial installation (1), complete update (2), status (4), start (5), stop (6), restart (7), rollback (9), or exit (0). For unattended deployment use `.\deploy.ps1 -Apply`. The development-only `-TestSQLite` switch is reserved for disposable CI tests, not production.

The local deployment-state.json records successful global versions, application commits, configuration fingerprints and previous backup location. An unchanged healthy release skips rebuilding. A changed release stages and rebuilds both applications before switching services. Rollback restores the previous managed application snapshot, not the database or images; it refuses automatic rollback if configuration or secrets changed. Keep backups protected because they may include backend environment files. Existing installations without version state receive V1 after their first successful managed update. No historical version is invented.
