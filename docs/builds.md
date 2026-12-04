# GitHub Actions and releases

GitHub Actions runs the automation defined in
[`appimage.yml`](../.github/workflows/appimage.yml). The build script itself is
`packaging/build_appimage.py`; it works locally as well as on GitHub.

**CI (continuous integration)** checks changes automatically.
**CD (continuous delivery)** prepares releases for users. For AppGlider that means
producing downloadable AppImages and checksums.

## Current workflow

On pushes, pull requests and manual dispatch, the workflow:

1. Starts an Ubuntu 22.04 x86_64 runner and checks out the repository and
   [nimvcl](https://github.com/Vyrnexis/nimvcl) at the pinned commit (`NIMVCL_REF`).
2. Installs system packages, builds the pinned SDL3, SDL3_ttf and SDL3_image releases from
   source (cached by version), installs Nim (`NIM_VERSION`) and the nimble dependencies.
3. Runs `bash scripts/test.sh` with SDL's dummy video driver.

Version-tag pushes and manual dispatch also build the AppImage, and open it with a disposable
first-run home to check startup and the command line. They upload the AppImage, its `.zsync`
file and `SHA256SUMS.txt` as a workflow artifact. In CI the build fails if no `.zsync` file is
made (see [Build the AppImage](development.md#build-the-appimage)). Ordinary branch pushes and
pull requests skip packaging, so pushing a commit and its tag builds the AppImage only once.
A separate job validates the AppStream metadata on Ubuntu 24.04.

[`catalog.yml`](../.github/workflows/catalog.yml) builds the command line and checks
[the community catalog](catalogs.md) with `check-catalog` when the catalog or the check
changes.

Open **Actions → Linux AppImage**, select a successful tag or manual run and download
**AppGlider-x86_64** under **Artifacts**. GitHub requires a signed-in
account with repository access to download workflow artifacts. Restore the AppImage's
executable permission with `chmod +x` after downloading.

The build job has read-only repository permissions. Only the tag-triggered release job
can write releases. The YAML file must be committed and pushed to a GitHub repository
before GitHub can execute it.

## Release process

| Trigger | Result |
| --- | --- |
| Pull request or ordinary push | Checks and tests |
| Manual dispatch | Checks, tests and a test-build artifact |
| Version tag such as `v2.0.0` | Checks, tests, build and a draft GitHub Release (marked as a pre-release when the tag contains `-`) |
| Maintainer publishes the draft | AppImage and checksum become release downloads |

To prepare a release:

1. Set the version in `appglider.nimble` and `src/appglider/version.nim`, for example `2.0.0`,
   add it to the `<releases>` list in `packaging/io.github.vyrnexis.AppGlider.appdata.xml`,
   and update any version numbers written in the docs. The interface and HTTP User-Agent use
   `version.nim`. Commit the changes.
2. Push that commit to the GitHub repository.
3. Create and push the matching tag:

   ```sh
   git tag v2.0.0
   git push origin v2.0.0
   ```

The tag must exactly match `v` plus the version in `appglider.nimble`; a mismatch stops the
build, as does a `version.nim` or newest AppStream release that differs.
After all checks pass, the release job downloads the tested artifact, verifies its checksum
and creates a draft on the repository's **Releases** page. The draft contains the AppImage,
its `.zsync` file, `SHA256SUMS.txt`, the example catalog `artcraft.toml` (from
`src/appglider/assets/catalogs/`) and generated release notes. No additional personal access token is required;
the job uses GitHub's workflow token.

Test the AppImage on a real desktop, review the draft's notes, then choose **Publish release**.
Ordinary branch pushes, pull requests and manual builds do not create releases.
An existing release for the same tag is not overwritten; creating it again fails.
AppGlider's own update button reads the published release, so publish the draft before
expecting anyone to be offered the new version.

## References

- [GitHub Actions and continuous integration](https://docs.github.com/en/actions/about-github-actions/about-continuous-integration)
- [Workflow artifacts](https://docs.github.com/en/actions/concepts/workflows-and-actions/workflow-artifacts)
- [Downloading workflow artifacts](https://docs.github.com/en/actions/managing-workflow-runs-and-deployments/managing-workflow-runs/downloading-workflow-artifacts)
- [Managing releases](https://docs.github.com/en/repositories/releasing-projects-on-github/managing-releases-in-a-repository)
