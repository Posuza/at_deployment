# ESS Attendance Windows deployment

Three Servy services: frontend (Node static SPA server), backend (FastAPI), Caddy. The obsolete patrol report worker is stopped during deployment and unregistered only after successful health checks; existing files and exports are retained. Ports: frontend 3212, backend 8212, Caddy HTTP 9092, Caddy admin 2022. All except Caddy HTTP bind to loopback. API and uploads requests are forwarded unchanged to FastAPI. Frontend uses VITE_API_BASE_URL=same-origin; use the Caddy URL in browsers.

Prerequisites: elevated Windows PowerShell 5.1, Git, Python, Node/npm, Servy CLI, internet for dependencies and Caddy download, prepared external MySQL schema. The script clones/fast-forwards clean source checkouts under InstallRoot\source\backend and InstallRoot\source\frontend for each environment. Existing Desktop checkouts are not moved or deleted. Deployment shows named progress stages, network and HTTP health checks, source commit IDs, and records successful versions in deployment-state.json. This history is informational; manual rollback is not yet implemented. No GitSync option. The browser URL is resolved automatically from the installed runtime or backend .env, then the legacy config if present, otherwise the Windows hostname and Caddy port. Interactive deployment allows confirming or changing it. It is stored in installed runtime.config.json and backend .env, not in the editable deployment config. For development use a separate install root, storage path, database and ports.

Edit the single flat `deploy.config.json` and `deploy.secrets.json`. Copy only one complete object from `deploy.config.example.json` (a copy/paste reference, not parseable JSON). The active `Environment` and all repository, branch, port and path values come from the active config. The secrets file supplies all database settings (including db.name) and nested SMTP settings. The installer generates a JWT signing key on first installation and preserves the installed backend key on updates. Never commit real credentials.

```powershell
.\deploy.ps1 -DryRun
.\deploy.ps1
.\deploy.ps1 -Status
```

Persistent images: InstallRoot\uploads is a junction to MediaStoragePath (default D:\ESS\ess_ta\at_image for production or D:\ESS\Ess_TA_DEV\at_image for development); existing /uploads URLs remain unchanged. Existing conflicting directories or junctions require manual reconciliation. Existing images on C: must be backed up and migrated explicitly before switching to D:. The installer checks that the configured storage drive exists and does not silently fall back to C:. Exports remain in InstallRoot\exports. Frontend logs are in InstallRoot\logs\frontend. The installer builds the candidate before stopping services, recreates Python venv at the final path, backs up the unified script, runtime configuration and app folders, and attempts rollback on failure. Existing unified service registrations are retained. Legacy four-runner registrations are rejected before deployment; back up data, stop and unregister the old ESS TA services with Servy, and archive the old runner files outside InstallRoot before switching. Do not remove application folders or images. DryRun is a plan, not a runtime test or port availability check.

Windows/Servy integration and complete MySQL schedule compatibility must be tested before production use. The uploaded local backend may differ from the GitHub main branch. No database migration is performed.

## Unified service entry point

The installer copies itself to InstallRoot\deploy.ps1 and writes a non-secret runtime.config.json. Servy starts the same installed script with -Mode Frontend, Backend or Caddy. Run deployment and status commands from the source deployment directory. The generated Node server and Caddyfile are still required application files, not extra PowerShell runners.

Development defaults: frontend 3213, backend 8213, Caddy HTTP 9093, Caddy admin 2023, install root C:\ESS\Ess_TA_DEV. Verify these ports and the database are isolated before deploying. Preserve local path customizations in the active deploy.config.json. Existing public URLs are reused from the installed runtime or backend environment. For reverse-proxy domains, confirm the actual external browser URL during interactive deployment.

## Interactive installation

Run `.\deploy.ps1` in elevated Windows PowerShell. The menu reads the active environment from the config. Launching deploy.ps1 interactively prompts for the installation drive before showing the main menu, as in ESS MO, and saves the selected root while retaining the independently configured image storage. Install / Update from the menu reuses that selection without asking again. Direct interactive deployment with -Environment still prompts; status, configuration and unattended operations do not. It validates saved database settings, shows only DB/SMTP configured status and the secrets file path, then asks Continue deployment? (Y/n), as in ESS MO. Enter accepts; N cancels. Use menu option 3 to edit credentials. Missing required database values are prompted interactively. Detailed preflight is shown during installation or menu option 10, not at menu startup. Existing installation drives cannot be moved automatically. Select Install / Update, configuration, secrets, status, start, stop, restart, dry run, or open the active configuration. An optional `-Environment` argument is a compatibility assertion only; it must match the file. Use `-NonInteractive` for unattended deployment with completed settings. JWT keys are generated automatically during installation, not entered in the secrets menu. No alternate environment is loaded. The installer retains its automatic failure rollback; no database migration is performed.

## Files to edit

- `deploy.config.json`: one active, valid JSON object. Default template is production. For development, copy the development example instead and supply the appropriate values.
- `deploy.secrets.json`: one active secrets object with db and smtp sections. Keep it private. JWT signing keys are stored in the installed backend .env and preserved verbatim on updates, including previously derived development keys. Back up this file securely. The retired patrol report queue key is no longer required by deployment. Older local secrets files must be migrated: move DatabaseName from deploy.config.json to db.name, and move SmtpHost/SmtpPort/SmtpUser/SmtpPassword/EmailFrom to smtp.host/port/user/pass/from. SMTP is optional; clear its credential values if unused.
- `deploy.config.example.json`: two commented copy/paste reference objects; deliberately not valid standalone JSON. Never parsed by the installer.
- `deploy.secrets.example.json`: reference only.

Back up existing local configuration and secrets before pulling. For migration from nested config, retain just the selected environment object, without its outer wrapper. Changing environments does not migrate or remove existing services; the installer refuses installation when other-environment services are registered. Verify database, ports, paths and backups before deployment. Do not use the same database for unrelated environments.
