# Design

**Status:** proposed 2026-12-17. Build steps 1 to 3 are done: the Terraform and the key are applied,
and the publish workflow for downloads, apt and dnf ran on GitHub and AWS with a throwaway package.
The Homebrew part of step 4 is written and passes `scripts/test.sh` against a local repository; it
has not pushed to GitHub. "Agreed" sections were decided before this record was written. "Proposed"
sections are open to change in review. "Settled" marks what step 2 decided.

This repository publishes UFO Soft's apps to `packages.ufosoft.app` and updates their listings in
Homebrew, the AUR and winget. App repositories build and sign their own installers. This
repository signs the Linux packages and publishes everything.

## A release (agreed)

1. A release tag in the app's repository builds every installer and uploads them to a private
   staging bucket, under `<app>/<version>/`.
2. Someone starts the publish workflow here by hand with two inputs, the app and the version.
3. The **check** job reads the staged files, compares them with the app's file (below), and prints
   each file's name, size and SHA-256. It has no access to the signing key.
4. An approver reads that list and approves the **publish** job.
5. The publish job fetches the files again and stops if a checksum differs from the check job's.
   It signs, tests and publishes them.

Starting the publish run automatically when a build finishes is left out for now. It needs a
GitHub App whose key sits in every app's repository.

Rejected: a reusable workflow that each app calls. The job would run as the app's repository, so
AWS would have to trust a list of repositories with the signing key, and the Homebrew, AUR and
winget logins would be copied into each app.

## Apps (agreed)

Each app has one file here. The field names are a proposal.

```yaml
# apps/starman-desktop.yml
name: Starman
description: Run and watch many browser sessions at once
homepage: https://starman.ufosoft.app
channels: [homebrew, apt, dnf, aur, winget]
packages: [starman-desktop]
files:
  - Starman-{version}-arm64.dmg
  - Starman-{version}-x86_64.AppImage
```

- A run stops if a listed file is missing or an unlisted file is present.
- `packages` names the Linux packages the app may publish. A run stops on any other name, and on a
  package marked to install on, or replace something on, machines without the app.
- The version has to be `X.Y.Z`. Release candidates are never published.
- Adding an app takes one pull request: its file, and its upload role in the Terraform.

## Versions (agreed)

- Every version's files stay downloadable, because listings point at exact files. Removing one is
  a manual step.
- apt and dnf offer only the newest version of each app.
- A published file is never replaced. A run for a version that is already out may only finish what
  an earlier run left undone.

## The host

`packages.ufosoft.app` is a private S3 bucket behind CloudFront. The layout (settled):

| Path                           | Holds                                                                   |
| ------------------------------ | ----------------------------------------------------------------------- |
| `/ufosoft.asc`, `/ufosoft.gpg` | The public key, in both encodings                                       |
| `/apt/`                        | The apt repository: indexes under `dists/`, packages under `pool/`      |
| `/rpm/`                        | The dnf repository: `repodata/`, `packages/` and `ufosoft.repo`         |
| `/downloads/<app>/`            | Installers for macOS and Windows, the AppImage, the feeds `latest*.yml` |

Files that never change are cached for a year and marked immutable. Indexes, feeds, the keys and
`ufosoft.repo` are sent with `no-cache`, and the run clears them from CloudFront. The host bucket's
policy refuses a write without `If-None-Match` to any path except those, so S3 itself keeps a
published file from being replaced.

Within a run (settled), uploads go in this order. A failure between any two steps is finished by
running the same version again, since each step repeats without harm.

1. The version, as the app's newest, in the reprepro bucket. From here an older version is
   refused, even if this run stops.
2. Packages and installers, each with `If-None-Match: *`.
3. reprepro's database. A later run of any app then indexes these debs, which are already up.
   Stored after the indexes instead, a failed store would let the next app's run drop them.
4. The indexes, each repository's top file (`Release`, `InRelease`, `repomd.xml`) last, so an
   index never names a file that is not there yet.
5. The feeds.

## Linux repositories

Users add the repository with setup commands (agreed). The packages do not add it on install, so
they need no scripts that change system settings as root. The download page shows those commands
and the AppImage, which updates itself. It does not offer a bare deb or rpm, because someone who
installs one gets no updates.

Tooling (settled):

- **apt:** `reprepro`, suite `stable`, component `main`, amd64 and arm64. It keeps a database
  between runs, stored in its own private bucket. It signs the index, which lists every package's
  checksum. By default it keeps one version of a package per architecture, so a new version
  replaces the old one in the index. It needs no earlier deb present: it drops the old one from
  its database and logs it as not found, and the host keeps the file. A deb it already holds is
  skipped, and a different deb under the same version is refused.
- **dnf:** `createrepo_c` indexes the new rpms, then `mergerepo_c --method nvr` merges that with
  the host's current `repodata/`, keeping the newest rpm of every app. It reads only metadata, so
  other apps' rpms need not be present. Each rpm is signed with `rpmsign` and `repomd.xml` with
  `gpg`. `ufosoft.repo` turns on both checks, `gpgcheck` and `repo_gpgcheck`. Signing changes only
  an rpm's signature header, so a rerun compares header and payload digests with the host's copy
  and indexes that copy.
- **Test before publishing:** the run serves the new repositories locally, then installs the app
  from them with apt in an Ubuntu container and with dnf in a Fedora container, with the setup
  commands in the README. Both check signatures against the public key users have.
- **The newest version** of each app is a file in the reprepro bucket, `versions/<app>`. A run
  refuses a version older than it.

## The signing key (agreed)

One GPG key signs every app's Linux packages, so users import it once.

- RSA 4096, with no subkeys and no expiry date. Its user ID is
  `UFO Soft Packages <admin@ufosoft.dev>`, to move to `packages@ufosoft.dev` once that exists.
- It is stored in AWS Secrets Manager. The publish job is the only workflow that can
  read it. People with administrator or power user access to the account can too, which is how it is
  loaded. A backup is kept in a password manager.
- It is generated by hand on a person's machine, never in CI.

Why not the alternatives:

- **An offline primary key with a signing subkey:** rpm can
  [silently fail](https://www.google.com/linuxrepositories/) to import a new subkey for a key it
  already has, so replacing a subkey would probably mean a re-import anyway.
- **AWS KMS:** the key could never be copied, but GPG cannot use it without a bridge that would
  sit in every release. RSA keeps a later import into KMS possible.
- **An expiry date:** Linux users who miss the refresh stop getting updates on that date.

If the key leaks, it is replaced: a new key, every index and current rpm signed again, and an
announcement telling Linux users to import it. Until a user does that, their machine trusts the
leaked key for this repository, so an attacker who can also serve them packages can install one.

## Access

**GitHub** (agreed): the repository is public. `main` takes changes only through pull requests,
administrators included. The publish job uses an environment named `publish`, which needs an
approval and runs only from `main`. Proposed settings for it:

- Any organization owner can approve, including the person who started the run.
- Administrators cannot skip the approval. GitHub lets them by default.
- One run at a time, with later runs waiting. GitHub cancels a waiting run by default when another
  one is queued. Settled: `concurrency` with `queue: max`, which GitHub documents as up to 100
  waiting runs, started in order.
- The publish workflow cannot be called from another workflow.
- The publish job uses no third-party action except GitHub's checkout and AWS's credentials
  action, both pinned to a commit.

Nothing above relies on the repository being public, except that GitHub's Free plan offers branch
protection and approvals only for public repositories. Making it private needs a paid plan, and on
Team it would lose the approval step.

**AWS** (proposed): Terraform lives in `infra/`, is applied by hand, and keeps its own state. It
looks up the `ufosoft.app` zone and the GitHub login provider, which other stacks own.

| Role                | Used by                                                 | Can do                                                                                                  |
| ------------------- | ------------------------------------------------------- | ------------------------------------------------------------------------------------------------------- |
| Upload, one per app | The app's release workflow, on its release tags         | Write to its own staging folder                                                                         |
| Check               | The check job on `main`                                 | Read staging                                                                                            |
| Publish             | The publish job on `main`, in the `publish` environment | Read staging and the signing key, write to the host and the `reprepro` database, clear the host's cache |

The check and publish roles name this repository by its ID, the branch that started the run, and the
publish workflow by its file on `main`, so another branch or repository is refused. Staged
files are deleted after 30 days.

## Homebrew, AUR and winget

The publish job updates these last, once the files are live.

- **Homebrew:** a cask in the public repository `ufo-soft/homebrew-tap`, which users add with
  `brew tap ufo-soft/tap`. For an app with the `homebrew` channel, the job's last step writes
  `Casks/<app>.rb` from the app's file and the SHA-256 of the dmg it just published, and commits
  and pushes it only if it changed, so a rerun changes nothing. It pushes over SSH with a deploy
  key that can write to the tap only, stored as the `publish` environment's secret
  `HOMEBREW_TAP_DEPLOY_KEY`, and checks GitHub's host key against a fixed copy. The cask never
  goes back a version: the job refuses a version older than the app's newest before it uploads
  anything, and nothing else writes to the tap.
- **AUR:** a `-bin` package built from the deb.
- **winget:** a pull request to Microsoft's public repository, which Microsoft reviews.

Each needs a login, stored as a secret on the `publish` environment. Which accounts own the AUR
package and open the winget pull requests is not decided.

The values from the app's file that go into the cask are checked against strict patterns first, so
none can end a Ruby string. A description that does not fit is refused, not rewritten.

## Build order (proposed)

1. Terraform: the buckets, the host and the roles. Then the key, generated by hand and stored.
2. The check and publish jobs for downloads, apt and dnf. With the layout settled, a bucket policy
   refuses to overwrite the files that never change. Done, and the bucket policy is applied.
3. Proof with a throwaway package. Done on 2026-12-17: two versions were published and installed
   with apt and dnf, and an upgrade between them worked. These were refused: a run from another
   branch, a missing file, an extra file, and a file changed between the two jobs. The test app
   was removed afterwards.
4. Homebrew, AUR and winget, with the first real app. Homebrew is written and passes
   `scripts/test.sh`; no app has the channel yet, since the Starman desktop app's dmg is unsigned.
   AUR and winget are not built.

## Known limits

- The approver is the check on what an app's repository uploads. A compromised app build can stage
  a bad file. The list shows names, package names and checksums, not what the app itself does.
- The AppImage and the Linux packages carry no signature from the app's own build. The packages
  are signed here. The AppImage is not signed, so its updates rely on HTTPS and on who can write
  to the host.
- While indexes upload, an apt or dnf client can read an old index with a new one and report a
  mismatch. Running the update again fixes it.
- Once a run records its version, older versions of that app are refused, even if the run never
  finishes. A version that should not go out is replaced by a newer one.
- The bucket policy also refuses a copy onto a path that never changes, so an earlier object
  version there is restored by deleting the current one and uploading it with `If-None-Match`.

## Not verified

Each is settled in the build step that needs it.

- That the GitHub settings above behave as documented on the Free plan.
- That S3 accepts the bucket policy's `NotResource` deny. AWS documents `NotResource` for IAM
  policies and the `s3:if-none-match` key for bucket policies, but shows no bucket policy that
  uses `NotResource`.
- That `aws s3 cp` reports a missing object with `(404)`, which the publish job reads as "not
  published yet". Any other failure stops the run.
- That the deploy key can push to the tap from the runner. `scripts/test.sh` pushes to a local
  repository, without SSH.

Settled by `scripts/test.sh`: `reprepro` offers only the newest version by default and works
without earlier packages present locally.
