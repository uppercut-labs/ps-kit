# Releasing

Every package is versioned and released on its own. A release only goes out after the release gate passes on the source tree, the git history and the exact file that will be uploaded.

Everything below is PowerShell except the gate, which is Python 3 and runs the same on Windows, macOS and Linux. Run the commands in `pwsh` (PowerShell 7).

1. Bump `ModuleVersion` in `packages/<name>/<Module>/<Module>.psd1` and note the change in `ReleaseNotes` and in the package README if behavior changed.
2. `./tools/Invoke-Check.ps1` (validates every manifest, then runs every Pester test).
3. Pack the module into a `.nupkg`:

   ```powershell
   New-Item -ItemType Directory -Force ./dist | Out-Null   # Compress-PSResource needs the folder to exist
   Compress-PSResource -Path ./packages/<name>/<Module> -DestinationPath ./dist
   ```

4. `python tools/release_gate.py --artifact dist/<Module>.<version>.nupkg`
   - The gate runs [`uppercut-publish-scan`](https://github.com/uppercut-labs/py-kit/tree/main/packages/uppercut-publish-scan) and `gitleaks`. They look at every file of any size, at every commit, and at the files inside the artifact.
   - The gate needs [`uv`](https://docs.astral.sh/uv/), `gitleaks` on `PATH` or in `GITLEAKS`, and `RELEASE_GATE_DENYLIST` (a private file of strings that must never ship, kept outside this repo).
   - The gate also needs `RELEASE_GATE_ALLOWED_EMAILS`, a comma-separated list of the commit author and committer emails it accepts. Any other address in the history fails the gate. For this repository: `packages@uppercut-labs.com` (the commit identity), the maintainer's GitHub `users.noreply.github.com` address, and `noreply@github.com` (the committer GitHub records on merged pull requests).
   - Exit code 0 is the only passing result.
5. Publishing to the PowerShell Gallery is optional. A `.nupkg` made in step 3 is the file the gate scanned:

   ```powershell
   Publish-PSResource -NupkgPath ./dist/<Module>.<version>.nupkg -Repository PSGallery -ApiKey $env:PSGALLERY_API_KEY
   ```

   Without a gallery release, the module installs from a clone of this repository or from the GitHub release page.
6. Tag the commit `<name>@<version>` and push the tag.

7. Refresh the kits catalog. The release is not finished until this pull request is open. After the tag is pushed and the registry upload is done (or queued), clone the site repository that builds kits.uppercut-labs.com into a new folder, so the kit checkouts are fresh, and run this from its root:

   ```sh
   npm ci
   git switch -c kits-catalog-<name>-<version>
   node --import tsx scripts/refresh-kits-catalog.ts --kits ../kits
   git add content/kits/catalog.json
   git commit -m "Refresh the kits catalog for <name> <version>"
   git push origin HEAD
   gh pr create --fill
   ```

   The script clones the five kits into `../kits`, reads each package's manifest, npm, PyPI and the release tags, and rewrites `content/kits/catalog.json`. Open the pull request even if the upload is only queued: the catalog then shows the tag install line, and a second refresh after the upload moves it to the registry. `node --import tsx scripts/refresh-kits-catalog.ts --kits ../kits --check` exits 1 when the snapshot and the sources still differ.

Releases are made from a maintainer machine. This repository does not use hosted CI for publishing.
