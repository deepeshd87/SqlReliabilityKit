# SqlReliabilityKit — testing & deploy notes

## Before you publish, run locally
```powershell
Install-Module dbatools -MinimumVersion 2.0.0 -Scope CurrentUser
Install-Module Pester   -MinimumVersion 5.0.0 -Scope CurrentUser -SkipPublisherCheck
Test-ModuleManifest .\SqlReliabilityKit.psd1
Invoke-Pester .\Tests
Import-Module .\SqlReliabilityKit.psd1 -Force
```

## Publish to PowerShell Gallery
Publishing is manual (there is no publish workflow yet).

1. Make sure `main` is green in CI and that `ModuleVersion` in `SqlReliabilityKit.psd1` and the
   newest version in `CHANGELOG.md` match.
2. Get an API key: powershellgallery.com -> account -> API Keys. Scope it to push
   `SqlReliabilityKit` only, and never commit it.
3. Copy only the module files into a folder named exactly `SqlReliabilityKit`
   (PowerShellGet requires the folder name to match the module name):
   `SqlReliabilityKit.psd1`, `SqlReliabilityKit.psm1`, `Public\`, `Private\`, `LICENSE`,
   `README.md`, `CHANGELOG.md`.
4. Publish from the folder above it:
   ```powershell
   Publish-Module -Path .\SqlReliabilityKit -NuGetApiKey $apiKey -Verbose
   ```
5. Tag the release on GitHub (Releases -> Draft a new release, tag `vX.Y.Z`) and paste the
   version's CHANGELOG section as the release notes.

## Report usage
Test-SqlRestoreChain -SqlInstance sql01 -MaxRpoHours 4 |
    Export-SqlReliabilityReport -Path .\dr-audit.html -Title 'Quarterly DR Audit' -PassThru | Invoke-Item

## Known issues
See the "Known issues" section of `CHANGELOG.md` and the open GitHub issues.