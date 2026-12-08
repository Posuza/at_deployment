# ESS Attendance Windows deployment

Three Servy services: frontend (Node static SPA server), backend (FastAPI), Caddy. The obsolete patrol report worker is stopped during deployment and unregistered only after successful health checks; existing files and exports are retained. Ports: frontend 3212, backend 8212, Caddy HTTP 9092, Caddy admin 2022. All except Caddy HTTP bind to loopback. API and uploads requests are forwarded unchanged to FastAPI. Frontend uses VITE_API_BASE_URL=same-origin; use the Caddy URL in browsers.

Prerequisites: elevated Windows PowerShell 5.1, Git, Python, Node/npm, Servy CLI, internet for dependencies and Caddy download, prepared external MySQL schema. The script clones/fast-forwards clean production source checkouts in the parent directory; development uses a separate ess-ta-development-source subdirectory. No GitSync option. Set FrontendPublicUrl or enter it at deployment. For development use a separate install root, storage path, database and ports.

Edit the included deploy.config.json, which contains production and development sections. The installer selects the section using the interactive menu or -Environment production / -Environment development. deploy.config.example.json is the reference template. Edit the included deploy.secrets.json with your own database connection credentials and optional SMTP settings. Both environments use the same flat credentials structure; set DatabaseName separately in the two sections of deploy.config.json. The names must differ. Existing production signing keys are preserved; development keys are derived separately. The example file is a reference. If migrating from the previous nested format, back up your local secrets file, then transfer the chosen shared credentials to the flat structure and database names to the respective sections of deploy.config.json. Never commit actual credentials.

```powershell
.\deploy.ps1 -Environment production -DryRun
.\deploy.ps1 -Environment production
.\deploy.ps1 -Environment production -Status

.\deploy.ps1 -Environment development -DryRun
.\deploy.ps1 -Environment development
.\deploy.ps1 -Environment development -Status
```

Persistent images: InstallRoot\uploads is a junction to MediaStoragePath (default InstallRoot\at_image); existing /uploads URLs remain unchanged. Existing conflicting directories require manual reconciliation. Exports remain in InstallRoot\exports. Frontend logs are in InstallRoot\logs\frontend. The installer builds the candidate before stopping services, recreates Python venv at the final path, backs up the unified script, runtime configuration and app folders, and attempts rollback on failure. Existing unified service registrations are retained. Legacy four-runner registrations are rejected before deployment; back up data, stop and unregister the old ESS TA services with Servy, and archive the old runner files outside InstallRoot before switching. Do not remove application folders or images. DryRun is a plan, not a runtime test or port availability check.

Windows/Servy integration and complete MySQL schedule compatibility must be tested before production use. The uploaded local backend may differ from the GitHub main branch. No database migration is performed.

## Unified service entry point

The installer copies itself to InstallRoot\deploy.ps1 and writes a non-secret runtime.config.json. Servy starts the same installed script with -Mode Frontend, Backend or Caddy. Run deployment and status commands from the source deployment directory. The generated Node server and Caddyfile are still required application files, not extra PowerShell runners.

Development defaults: frontend 3213, backend 8213, Caddy HTTP 9093, Caddy admin 2023, install root C:\ESS\Ess_TA_DEV. Verify these ports and the database are isolated before deploying. Existing production configuration defaults are preserved; restore any local production URL or path customization in the production section of deploy.config.json before deploying.

## Interactive installation

Run`.\deploy.ps1` from elevated Windows PowerShell (without arguments). Select production or development, then Install / Update. Missing configuration and credentials are collected automatically and saved locally. Existing valid credentials and generated keys are retained. Password prompts are masked. Use menu options 2 and 3 to edit configuration and credentials. Menu options 4–7 show status, start, stop or restart only the selected environment's three services. Option 8 is a dry run; option 9 switches environments. Automatic rollback on a failed deployment is retained; manual rollback of a successful deployment is not provided.

Direct commands:`.\deploy.ps1 -Environment development -Configure` or`.\deploy.ps1 -Environment development -ConfigureSecrets`. Use` -NonInteractive` on direct deployment to fail rather than prompt for missing values. DryRun and Status do not initialize files. Configuration edits modify the tracked deploy.config.json locally; keep those edits when updating the source checkout. Never commit credentials. Separate database names, signing keys, install roots, image storage and port sets are required. External port conflicts and database aliases still need administrator verification.

## Files to edit

- `deploy.config.json`: actual editable configuration for both environments. Set each database name, public URL, ports and installation path as needed.
- `deploy.secrets.json`: actual editable shared credentials (placeholder values are included in Git).
- `deploy.config.example.json` and `deploy.secrets.example.json`: reference templates; no edits required.

If upgrading from the two older environment config files, back them up before pulling and transfer local customizations to the matching sections in deploy.config.json. The installer saves only the selected environment section, retaining the other section.
