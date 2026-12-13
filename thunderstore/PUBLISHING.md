# Publishing SizeScoreMod to Thunderstore

The package is published as **`goodteam/SizeScoreMod`** in the
[MECCHA CHAMELEON community](https://thunderstore.io/c/meccha-chameleon/p/goodteam/SizeScoreMod/).

## Complete release workflow

Run every step from the repository root. The version being released is the one held
by the single version source below; the same procedure applies to any later bump.

### 1. Bump the single version source

`SIZESCORE_MOD_VERSION` in [`native/build.bat`](../native/build.bat) is the **only**
place the release version is defined. It is compiled into the DLL as the ASCII
marker `SIZESCORE_MOD_VERSION=<value>` and mirrored by every other surface.
For a release, change it to the new SemVer and update **all** mirrors to the same
value — `thunderstore/publish.ps1` refuses to build or publish when any mirror is
missing or disagrees:

| Mirror | Location |
|---|---|
| `SIZESCORE_MOD_VERSION` (source of truth) | `native/build.bat` |
| `versionNumber` | [`../thunderstore.toml`](../thunderstore.toml) |
| `M.VERSION` | `Mod/SizeScoreMod/Scripts/size_math.lua` |
| newest release heading `## [x.y.z] …` | [`../CHANGELOG.md`](../CHANGELOG.md) |
| `EXPECTED_VERSION` | `tests/run_tests.py` |
| embedded DLL marker `SIZESCORE_MOD_VERSION=<value>` | produced by `native/build.bat` |

A missing `SIZESCORE_MOD_VERSION` marker, a missing `CHANGELOG.md` release heading
and a missing DLL-embedded marker are hard errors, not warnings.

### 2. Rebuild the native pair

```powershell
.\native\build.bat
```

`build.bat` links into a unique staging directory under `native/build`, hashes the
staged DLL, requires all three embedded markers
(`SIZESCORE_MOD_VERSION`, `SIZESCORE_SOURCE_SHA256`,
`SIZESCORE_BUILD_SCRIPT_SHA256`), writes the manifest there and validates the
pair. Only then are `Mod/SizeScoreMod/bin/SizeScoreHook.dll` and
`SizeScoreHook.sha256` committed **together**. Any failure after linking but
before the commit leaves the previous verified pair untouched; the commit itself
rolls back from `native/build/previous/`. A cross-session lock
(`native/build/.sizescore-build.lock`, `FileShare.None`, bounded retry,
`SIZESCORE_LOCK_TIMEOUT_SEC`, default 120 s) keeps concurrent builds and package
operations from changing the pair mid-copy.

Test-only interruption switch: setting `SIZESCORE_TEST_FAIL_AFTER_LINK=1` exits
with code 42 after the staged pair has been linked and validated, before the
commit. `tests/release_checks.py` uses it to prove the previous pair survives an
interrupted build; never set it for a release build.

### 3. Local verification (no token, no network, no upload)

```powershell
.\thunderstore\publish.ps1 -Check
```

`-Check` runs the real local package build (`tcli build`) in a temporary staging
folder and validates the result; it never verifies an account, uploads nothing
and does not delete repository files (a disposable `.pdb` in `bin/` survives).
It enforces the whole local contract:

- `thunderstore.toml` schema, package identity, dependencies, communities and
  categories;
- the package README and the 256×256 PNG icon (a missing icon is a failure);
- the full version set above (single source + every mirror);
- the staged release whitelist and the distributable template
  `Scripts/config.lua` (a `config.lua` containing local overrides is rejected);
- native-artifact freshness: `dll_sha256` (raw DLL), normalized
  `source_sha256` (`native/SizeScoreHook.cpp`) and normalized
  `build_script_sha256` (`native/build.bat`) against the manifest, **and** both
  hash markers embedded in the DLL plus the embedded `SIZESCORE_MOD_VERSION`;
- the final ZIP inventory against the whitelist (exact entry set, per-entry
  SHA-256, `manifest.json` fields — `description` and `website_url` are compared
  with `thunderstore.toml`, not merely checked for presence);
- the durable approved-artifact registry described in “Approved artifacts” below.

Normalization contract shared by `native/build.bat`,
`Install-SizeScoreMod.ps1` and `publish.ps1`: read the file as text, strip a
leading **U+FEFF** BOM, fold **CRLF/CR to LF**, encode UTF-8 **without BOM** and
take SHA-256 as lowercase hex. `dll_sha256` covers the raw DLL bytes.

### 4. Optional local package build

```powershell
.\thunderstore\publish.ps1 -Build
```

Same checks and real build as `-Check`, but keeps the validated ZIP in
`thunderstore/build/`. This is the **documented local build**; do not run
`tcli build` by hand (see “Package rules” below).

### Approved artifacts (audit finding 16)

`thunderstore/approved-artifacts.json` records, per version, the file name, byte
size and SHA-256 of an explicitly approved Thunderstore ZIP. It exists because a
same-version `-Build` once silently replaced an approved `1.1.3` artifact.

- `-Check` verifies the ZIP already present in `thunderstore/build/` against the
  registry (read-only — it never writes or deletes a ZIP).
- `-Build` compares the produced ZIP with the record for that version. A
  non-superseded mismatch **fails** with both hashes unless the new artifact is
  approved explicitly.
- **`-RecordArtifact`** approves a freshly built ZIP for the current version and
  updates the registry. Use it only after an explicit review of the change.
- **`-ReplaceArtifact`** is required, together with `-RecordArtifact`, when a
  same-version ZIP with different bytes would be overwritten. A different version
  always writes to its own path.
- Default publish mode compares timestamp-independent content digests and refuses
  to upload content that differs from the approved artifact.

Note: `tcli` stamps build timestamps into the ZIP entries, so two builds of
identical content have different bytes. The byte-identity guarantee therefore
applies to the **kept** artifact and to content digests, not to a fresh
temporary build.

### 5. Account check (network)

```powershell
.\thunderstore\publish.ps1 -CheckAccount
```

Validates the token and that its team matches the package namespace. The token
resolver is described below. Account verification is deliberately separate from
local artifact verification, so `-Check` needs no token and never touches the
network.

### 6. Publish

```powershell
.\thunderstore\publish.ps1
```

Runs local verification, then the account check, then uploads the **exact ZIP
that was validated locally** (`tcli publish --file …`). The default publish also
holds the release build lock while staging/building/uploading.

#### Fallback if the upload storage is unreachable

`tcli` uploads the package in chunks to **presigned DigitalOcean Spaces URLs**.
Some networks reset or time out connections to `*.digitaloceanspaces.com` while
`thunderstore.io` itself works. The 1.1.4 release hit exactly that: the API was
reachable, the token and team were valid, the package was built and validated, and
only the chunk upload failed.

The validated ZIP can then be uploaded through Thunderstore's **one-shot**
endpoint (`POST /api/experimental/submission/upload/`), which streams the file
through `thunderstore.io` instead of Spaces:

```powershell
ts-token                       # token resolves, team includes `goodteam`
ts-publish -Package .\thunderstore\build\goodteam-SizeScoreMod-<version>.zip `
           -Namespace goodteam -Community meccha-chameleon -Categories mods -Yes
```

`ts-publish` is the machine-wide helper described below
(`%USERPROFILE%\.thunderstore\Publish-ThunderstorePackage.ps1`); without `-Yes`
it only validates and prints the plan.

Rules for using it:

- Use it **only** after `publish.ps1 -Check` passed and the ZIP SHA-256 equals the
  value recorded for that version in `thunderstore/approved-artifacts.json`.
  `ts-publish` knows nothing about the approved-artifact registry, so the local
  gate is what keeps finding 16 intact.
- Upload the kept artifact from `thunderstore/build/`, never a fresh temporary
  build (`tcli` stamps entry times, so the bytes differ).
- Do not retry a partially failed `tcli publish` with a different ZIP; verify what
  actually reached Thunderstore first (step 7).

### 7. Post-publish

Verify the uploaded artifact and the page:

```powershell
$version = '<version just published>'

# latest version reported by the API — must be the version just released
Invoke-RestMethod 'https://thunderstore.io/api/experimental/package/goodteam/SizeScoreMod/'

# the public download must be byte-identical to the approved ZIP
Invoke-WebRequest "https://thunderstore.io/package/download/goodteam/SizeScoreMod/$version/" `
    -OutFile .\published.zip
(Get-FileHash .\published.zip -Algorithm SHA256).Hash
```

The download's SHA-256 must equal the value recorded for that version in
`thunderstore/approved-artifacts.json`. A mismatch means different bytes were
published: versions are immutable, so publish a fixed version instead of
retrying. Then check the page and wait for listing review if the community
requires it:
<https://thunderstore.io/c/meccha-chameleon/p/goodteam/SizeScoreMod/>.

## Package contents: staged release whitelist

`publish.ps1` never copies the whole `Mod/SizeScoreMod` tree. It builds from an
explicit staged release manifest (an immutable copy in a temporary folder) and
then validates the final ZIP entry-by-entry against it:

| Entry | Source |
|---|---|
| `mod/enabled.txt` | `Mod/SizeScoreMod/enabled.txt` |
| `mod/Scripts/config.lua` | `Mod/SizeScoreMod/Scripts/config.lua` — **distributable template only** |
| `mod/Scripts/config_defaults.lua` | `Mod/SizeScoreMod/Scripts/config_defaults.lua` |
| `mod/Scripts/main.lua` | `Mod/SizeScoreMod/Scripts/main.lua` |
| `mod/Scripts/size_math.lua` | `Mod/SizeScoreMod/Scripts/size_math.lua` |
| `mod/bin/SizeScoreHook.dll` | `Mod/SizeScoreMod/bin/SizeScoreHook.dll` |
| `mod/bin/SizeScoreHook.sha256` | `Mod/SizeScoreMod/bin/SizeScoreHook.sha256` |
| `icon.png` | `thunderstore/icon.png` (256×256 PNG) |
| `README.md` | `thunderstore/README.md` |
| `manifest.json` | generated by `tcli` from the package definition |

Everything else is excluded from the package **and nothing is deleted from the
repository**: `runtime/` diagnostics, local scripts or notes, `.pdb/.ilk/.obj/
.lib/.exp` byproducts, any extra Lua file. A `Scripts/config.lua` that is not the
empty distributable template makes the local build fail. The package definition's
`[[build.copy]]` source points at a reserved staging path, so a bare
`tcli build`/`tcli publish` fails loudly instead of shipping local files.

## Token: already configured, machine-wide

The service-account token is stored as the **user environment variable
`THUNDERSTORE_TOKEN`** (user-scope registry, `HKCU\Environment`), so it is not tied to this
repository and works for every project on this machine:

```powershell
# what is configured (already done, do not repeat unless rotating the token)
[Environment]::SetEnvironmentVariable('THUNDERSTORE_TOKEN', '<service-account token>', 'User')
```

### The token never travels on a command line (AUDIT_v3 HIGH-7)

Arguments of a process are readable by every process of the same user
(`Win32_Process`), are captured by process-audit logs (4688/Sysmon 1) and end up in dumps.
A Thunderstore service-account token is valid for **every package of the team**, so it is
never passed as `--token`:

- `publish.ps1` resolves the token from the environment / registry and exports it to the
  **tcli child process** through `TCLI_AUTH_TOKEN` (supported by tcli 0.2.4+), then restores
  the previous value. Nothing sensitive appears in any command line.
- `-Token` is **refused** by default. The legacy insecure fallback
  `-Token <t> -AllowTokenArgv` exists only for compatibility; it prints a security warning
  because the token then visibly appears on tcli's command line.
- `-PromptForToken` asks for the token with a hidden (`Read-Host -AsSecureString`) prompt
  when no environment/registry value is available (useful for CI-less machines and
  rotating the token).

### `$env:THUNDERSTORE_TOKEN` may be empty — this is expected

Environment variables are inherited from the **parent process**, not re-read from the
registry. A harness or terminal launched by a parent that predates the variable hands
every child an empty `$env:THUNDERSTORE_TOKEN`, even though the variable itself is set
correctly. Measured on this machine:

| Context | `$env:` | registry `User` | works |
|---|---|---|---|
| Agent shell in a long-running harness | empty | 40 chars | yes, via registry |
| Fresh environment block (scheduled task; same as after a reboot) | 40 chars | 40 chars | yes |

`publish.ps1` therefore resolves, in order: `SIZESCORE_TSTORE_TOKEN` (process env),
`THUNDERSTORE_TOKEN` (process env), `TCLI_AUTH_TOKEN` (process env), user-scope
`THUNDERSTORE_TOKEN`, machine-scope `THUNDERSTORE_TOKEN`, then `-PromptForToken`.

### Shared resolver and publisher (any chat, any project)

| Path | Purpose |
|---|---|
| `%USERPROFILE%\.thunderstore\Get-ThunderstoreToken.ps1` | token resolution: `-Token` → process env → user registry → machine registry → `-TokenFile` |
| `%USERPROFILE%\.thunderstore\Publish-ThunderstorePackage.ps1` | generic package validator + uploader for any community |
| `%USERPROFILE%\.local\bin\ts-publish.cmd` | PATH shim, also resolves the token (`ts-publish --help` equivalents below) |
| `%USERPROFILE%\.local\bin\ts-token.cmd` | prints where the token was found (never the token) |
| `%USERPROFILE%\.thunderstore\README.md` | full write-up: resolution order, API notes, rotation, security |

Anything that needs the token reads it the same way:

```powershell
. "$env:USERPROFILE\.thunderstore\Get-ThunderstoreToken.ps1"
if (-not $ThunderstoreToken) { throw 'no Thunderstore token configured' }
Invoke-RestMethod -Uri 'https://thunderstore.io/api/experimental/current-user/' `
    -Headers @{ Authorization = "Bearer $ThunderstoreToken" }
```

To rotate: create a new service account, re-set the variable, delete the old account.
The token is user-scoped and never written to this repository.

## One-time tool setup

```powershell
dotnet tool install --global tcli   # official Thunderstore CLI
```

`%USERPROFILE%\.dotnet\tools` is already on the user `PATH`; `publish.ps1` adds it for the
current process as well. `publish.ps1 -Check` and `-Build` need `tcli`; a missing
`tcli` is a hard failure (never a silent pass).

## Verifying the release contract automatically

```powershell
python tests\release_checks.py            # or: python tests\release_checks.py --root <repo>
```

The module runs every invariant above against temporary repository copies (no
network, no token, no upload, no real account) and ends with
`RELEASE CHECKS PASSED (n)`. Exit code `2` means `cl.exe` or `tcli` is not
available (`RELEASE CHECKS SKIPPED: <tool> not found`); exit code `1` means a
release invariant failed.

## Package rules that matter here

- **Layout.** Thunderstore's MECCHA CHAMELEON install rules map a package's `mod/` folder to
  `shimloader/mod/<namespace>-<name>` and `overlay/` to the game's `Binaries/Win64`. The mod
  payload therefore lives under `mod/` and must keep `enabled.txt`, `Scripts/` and `bin/`.
- **Dependency.** `Thunderstore-MecchaChameleon_UE4SS` is the community UE4SS overlay; it is
  required for the mod manager to provide RE-UE4SS.
- **UE4SS version.** The released `Thunderstore-MecchaChameleon_UE4SS-1.0.0` overlay ships a DLL
  with no fixed FileVersion. The native hook requires `4.0.0.0` and a compatible ABI, so the
  package README leads with the manual Steam installation using upstream RE-UE4SS v4.0.0.
- **Icon.** `thunderstore/icon.png` must stay exactly 256×256 PNG. It is regenerated by
  `python thunderstore/make_icon.py` (Pillow required).
- **AI disclosure.** Thunderstore asks authors to use the `AI Generated` category when a
  significant part of the mod was AI-generated. If that applies here, add
  `ai-generated` next to `mods` under `[publish.categories]` before publishing the next version.

## Uninstall / rollback

Versions cannot be edited after upload (only deprecated). Publish a fixed version instead.
