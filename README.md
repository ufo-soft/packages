# packages

Publishes UFO Soft's apps to <https://packages.ufosoft.app>: direct downloads, update feeds, and
the apt and dnf repositories. Updating the Homebrew, AUR and winget listings is not built yet. The
design is in [`docs/design.md`](docs/design.md), the AWS side in [`infra/`](infra/README.md).

## Publishing a release

1. The app's release workflow uploads every file in its `apps/<app>.yml` to the staging bucket,
   under `<app>/<version>/`.
2. Start **Publish** under Actions, on `main`, with the app and the version (`X.Y.Z`).
3. The check job lists each staged file's name, size, SHA-256 and upload time in the run summary,
   with the name, version and architecture of the package inside a `.deb` or `.rpm`.
   Find the app's release run for that version. Confirm it ran on the expected tag and that the
   tag's commit is on the app's default branch, since anyone who can push a tag there can stage
   files. Compare the checksums with that run's, then approve the `publish` environment.
4. The publish job signs the Linux packages, installs them from the new repositories in an Ubuntu
   and a Fedora container, and uploads.

A run stops on a missing or unlisted file, a package the app's file does not list, a file that
changed after the check job, a version older than the app's newest, or a file that is already
published with different content. To finish a run that stopped partway, run the same version again.

## Adding an app

One pull request with `apps/<app>.yml` and the app's upload role in `infra/main.tf`:

```yaml
# apps/starman-desktop.yml
name: Starman
description: Run and watch many browser sessions at once
homepage: https://starman.ufosoft.app
channels: [apt, dnf]
packages: [starman-desktop]
files:
  - Starman-{version}-arm64.dmg
  - Starman-Setup-{version}-x64.exe
  - Starman-{version}-amd64.deb
  - Starman-{version}-x86_64.rpm
  - Starman-{version}-x86_64.AppImage
```

- `channels` takes `apt` and `dnf`. An app with a `.deb` needs `apt` and an app with `apt` needs
  a `.deb`; the same holds for `.rpm` and `dnf`.
- `packages` lists the name set inside each `.deb` and `.rpm`, which is the name apt and dnf act
  on. Use only names that no other app or Linux distribution uses.
- A package cannot set an epoch, since one would outrank every later release. A `.deb` cannot be
  essential or name another source package, and an `.rpm` cannot obsolete or supplement another
  package.
- Every file name except a feed (`latest*.yml`) contains `{version}`, since a published file is
  never replaced. A package's own version must equal the release version.
- A `.deb` goes to the apt repository, an `.rpm` to the dnf repository, and every other file to
  `/downloads/<app>/`.

## Installing from the repositories

Nothing is published yet. Once it is, for apt:

```sh
sudo install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://packages.ufosoft.app/ufosoft.gpg | sudo tee /etc/apt/keyrings/ufosoft.gpg >/dev/null
echo 'deb [signed-by=/etc/apt/keyrings/ufosoft.gpg] https://packages.ufosoft.app/apt stable main' \
  | sudo tee /etc/apt/sources.list.d/ufosoft.list >/dev/null
sudo apt-get update
sudo apt-get install <package>
```

For dnf:

```sh
curl -fsSL https://packages.ufosoft.app/rpm/ufosoft.repo | sudo tee /etc/yum.repos.d/ufosoft.repo >/dev/null
sudo dnf install <package>
```

The key's fingerprint is `7F11 96B2 095A C3E3 3EB9 FA15 FDA1 3152 831F DD08`.

## Testing

`scripts/test.sh` runs the publish scripts end to end with throwaway packages and a throwaway key,
local directories standing in for the buckets. It needs only Docker. CI runs it on each pull
request, with `shellcheck` and `actionlint`.
