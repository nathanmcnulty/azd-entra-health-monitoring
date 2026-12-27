# Standalone upgrades and release notices

## Upgrade an existing project

Use PowerShell 7.6 or later and a separate trusted Git checkout containing
the exact installed and target release tags. Check out the reviewed target
in that source repository. From the root of your initialized project, run:

```powershell
../upstream/scripts/Update-Solution.ps1 -Source ../upstream -From $installedTag -To $targetTag
```

Review the release notes, permissions, configuration, and preview. Resolve
any conflicts before repeating the command with `-Apply`. The patch preserves
`.azure/`, local reports, `.env`, `.azdignore`, and edits outside the changed
patch context. It excludes development workflows and works in Git-backed
and Gitless source installs, including CRLF checkouts. Review the result
before starting any deployment separately.

The target must be a stable release. A prerelease baseline can use the
helper when its exact tag and `metadata.template` are known. For an untagged
installation or mismatched metadata, identify the baseline and review the
migration manually.

## Generate a notice for a stable tag

Set `metadata.template` in the reviewed release source to match the version
tag. Include migration guidance in the annotated tag message and add an
`Azd-Impact` trailer after a blank line:

```text
Describe the settings, permissions, and any manual steps operators must review.

Azd-Impact: both
```

Use `routine`, `configuration`, `permissions`, `both`, or `review`. Major
version changes and `review` mark the transition as breaking. A notice
describes the immediately previous stable tag. The first stable release has
no prior transition, and prereleases never replace the stable baseline.

To preview the notice locally from the exact tagged checkout:

```bash
python3 -B scripts/solution_release.py --from-tag "$tag" "$commit"
```

The existing protected-tag workflow builds and attests an optional
`azd-solution-update.json` from the verified tag object and uploads it next to
the original source tarball in the same Actions artifact. A tag without the
trailer follows the existing source-only path. Download and verify both
files using the same tag, commit, and signer-workflow checks when a notice
is present. If the existing release process attaches public assets, include
the verified notice with the source bundle and verify the downloaded bytes.
