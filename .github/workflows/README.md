# CI workflows

These workflows verify this config so breakage shows up before `darwin-rebuild switch`.

| Workflow | Trigger | Runner | What it does |
|---|---|---|---|
| `eval.yaml` | every push / PR | Linux (free, fast) | Evaluates every host. Catches syntax errors, bad options, module conflicts, per-host metadata branches. No build. |
| `build.yaml` | `flake.lock` change, nightly, manual | macOS | Full `nix build` of every host (macOS runners for the Macs, Linux for the NixOS VMs); pushes the NixOS results to Cachix. The Macs only pull: their closures contain the private billfiler source and the cache is public. |
| `renovate.yaml` | weekly, manual | Linux | Self-hosted Renovate: one grouped PR for the homelab compose images and one for the GitHub Actions these workflows use (rules in `/renovate.json`), both gated by Eval/Build. |
| `update-flake-lock.yaml` | weekly, manual | Linux | `nix flake update` as one PR, gated by Eval/Build. Needs the billfiler deploy key, which is why Renovate doesn't do it. |

## One-time setup

`build.yaml` needs the Cachix cache, `renovate.yaml` and
`update-flake-lock.yaml` need the deps bot (step 4), and every job that
evaluates the flake needs the billfiler deploy key (step 5).

### 1. Create a free Cachix cache

1. Sign in at <https://app.cachix.org> with GitHub (free tier: 5 GB).
2. Create a **public** cache named **`hodgesd-nix-config`**
   (must match the `name:` in `build.yaml` — change both if you pick another name).
3. Generate an **auth token**: cache → Settings → Auth Tokens → create a *push* token.

### 2. Add the token as a repo secret

```bash
gh secret set CACHIX_AUTH_TOKEN   # paste the token when prompted
```

### 3. (Optional) Make local `switch` pull from the cache

Add the cache as a substituter so your Macs download prebuilt paths instead of
recompiling. Put this in `hosts/common/darwin/base.nix` under `nix.settings`
(the public key is shown on the cache's page after you create it):

```nix
nix.settings = {
  substituters = [ "https://hodgesd-nix-config.cachix.org" ];
  trusted-public-keys = [ "hodgesd-nix-config.cachix.org-1:<PUBLIC_KEY_FROM_CACHIX>" ];
};
```

### 4. Deps bot (GitHub App)

`renovate.yaml` and `update-flake-lock.yaml` open their PRs as a GitHub App
you own, not as you. PRs opened under your own login (a PAT) never notify
you; that is how the image and flake.lock PRs sat unread from October to
December 2026. As a bot, every PR requests your review. An app token also
makes Eval/Build run on those PRs (a `GITHUB_TOKEN` PR would not), and each
run gets a fresh one-hour token limited to this repo.

1. <https://github.com/settings/apps/new>. Name: anything unique, e.g.
   `hodgesd-deps`. Homepage URL: this repo. Webhook: untick **Active**.
2. Repository permissions (Renovate's documented set, minus the optional
   Administration, Dependabot alerts and Merge queues): Checks, Commit
   statuses, Contents, Issues, Pull requests and Workflows all
   *read/write*; Metadata *read* (automatic). Organization permissions:
   none. "Only on this account". Create.
3. On the app's page, copy the **Client ID**, then:
   ```bash
   gh variable set DEPS_BOT_CLIENT_ID --body '<client id>'
   ```
4. **Generate a private key**; it downloads a `.pem`. Store it and delete
   the file:
   ```bash
   gh secret set DEPS_BOT_PRIVATE_KEY < ~/Downloads/<app>.*.private-key.pem
   rm ~/Downloads/<app>.*.private-key.pem
   ```
5. **Install App** → your account → **Only select repositories** →
   `nix-config`.
6. `gh workflow run renovate.yaml && gh workflow run update-flake-lock.yaml`.
   Renovate opens a new Dependency Dashboard issue under the bot's name;
   close the old one (#54). Then delete the `RENOVATE_TOKEN` secret and
   revoke that PAT.

Workflows is needed because every `uses:` in these workflows is pinned to a
commit SHA (a tag can be repointed at new code, and these jobs hold the
Cachix push token and the billfiler deploy key), and Renovate keeps those
SHAs current by editing `.github/workflows/`. GitHub refuses that push from a
token without it, so without it the "github actions" PR never opens. Pin a
new action the same way: `owner/repo@<full sha> # vX.Y.Z`.

### 5. billfiler deploy key

`flake.nix` has one private input, `billfiler`. Nix fetches it over `git+ssh`,
which the Macs satisfy with the SSH key they already have — but a runner has
no key, so **every Eval and Build job fails without this**, on all hosts, not
just the Macs.

Use a read-only deploy key scoped to that one repo, not a PAT: a PAT would
give the runner read access to every repo on the account.

Run it wherever `gh` is already authenticated — neither half of the key needs
to persist anywhere, it only has to reach the two endpoints.

```bash
# mktemp -d is 0700 on both macOS and Linux, unlike a guessable /tmp path.
d=$(mktemp -d)

# A throwaway keypair that exists only for CI.
ssh-keygen -t ed25519 -N "" -C "nix-config CI" -f "$d/key"

# Public half -> the billfiler repo, read-only (no --allow-write).
gh repo deploy-key add "$d/key.pub" --repo hodgesd/billfiler --title "nix-config CI"

# Private half -> this repo's secrets.
# --repo, not the cwd's remote: run from the wrong checkout and this would
# store the private key as a secret on THAT repo, where its workflows can read
# it -- while CI here still has nothing.
gh secret set BILLFILER_DEPLOY_KEY --repo hodgesd/nix-config < "$d/key"
rm -rf "$d"
```

Plain `rm`, not `shred`: `shred` is GNU coreutils and macOS does not ship it,
so on a Mac that line would fail and leave the private key on disk — the
opposite of the intent. `rm -P` is no better on APFS by Apple's own
documentation. It is a read-only key scoped to one repo; if in doubt,
`gh repo deploy-key delete` and run this again.

Verify:

```bash
gh repo deploy-key list --repo hodgesd/billfiler
gh secret list --repo hodgesd/nix-config | grep BILLFILER
```

`.github/actions/private-flake-key` installs it before nix runs. It fails with
a named error if the secret is missing, rather than letting nix die on an
opaque credential prompt.

**Renovate does not get this key.** Its `lockFileMaintenance` ran
`nix flake update` inside the Renovate container, which cannot see the
runner's `~/.ssh`, and failed every week from 2026-11-08 without a PR. So
flake.lock belongs to `update-flake-lock.yaml`, which installs the key like
Eval/Build do, and Renovate no longer runs its `nix` manager.
