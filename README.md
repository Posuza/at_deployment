# ESS Attendance Windows deployment

Four Servy services: frontend (Node static SPA server), backend (FastAPI), report worker, Caddy. Ports: frontend 3212, backend 8212, Caddy HTTP 9092, Caddy admin 2022. All except Caddy HTTP bind to loopback. API and uploads requests are forwarded unchanged to FastAPI. Frontend uses VITE_API_BASE_URL=same-origin; use the Caddy URL in browsers.

Prerequisites: elevated Windows PowerShell 5.1, Git, Python, Node/npm, Servy CLI, internet for dependencies and Caddy download, prepared external MySQL schema. The script clones/fast-forwards clean source checkouts in the parent directory. No GitSync option. Set FrontendPublicUrl or enter it at deployment. For development use a separate install root, storage path, database and ports.

Copy deploy.secrets.example.json to deploy.secrets.json only if it does not exist. Fill in database credentials and unique random keys; keep existing keys on upgrades. SMTP credentials are optional if unused. No frontend credentials are required. Never commit secrets. Back up the database and images before deployment.

```powershell
.\deploy.ps1 -DryRun
.\deploy.ps1
.\deploy.ps1 -Status
```

Persistent images: InstallRoot\uploads is a junction to MediaStoragePath (default InstallRoot\at_image); existing /uploads URLs remain unchanged. Existing conflicting directories require manual reconciliation. Exports remain in InstallRoot\exports. Frontend logs are in InstallRoot\logs\frontend. The installer builds the candidate before stopping services, recreates Python venv at the final path, backs up the unified script, runtime configuration and app folders, and attempts rollback on failure. Existing unified service registrations are retained. Legacy four-runner registrations are rejected before deployment; back up data, stop and unregister the old ESS TA services with Servy, and archive the old runner files outside InstallRoot before switching. Do not remove application folders or images. DryRun is a plan, not a runtime test or port availability check.

Windows/Servy integration and complete MySQL schedule compatibility must be tested before production use. The uploaded local backend may differ from the GitHub main branch. No database migration is performed.

## Unified service entry point

The installer copies itself to InstallRoot\deploy.ps1 and writes a non-secret runtime.config.json. Servy starts the same installed script with -Mode Frontend, Backend, Worker or Caddy. Run deployment and status commands from the source deployment directory. The generated Node server and Caddyfile are still required application files, not extra PowerShell runners.
