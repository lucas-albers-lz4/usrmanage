# GitHub publish checklist

## One-time setup

- [ ] Public repo `lucas-albers-lz4/usrmanage`
- [ ] Public repo `lucas-albers-lz4/usrmanage-packages` with Pages from `gh-pages`
- [ ] Generate keys:

```sh
usign -G -s opkg-secret.key -p public.key -c "usrmanage opkg feed"
openssl genrsa -out apk-secret.rsa 4096
openssl rsa -in apk-secret.rsa -pubout -out usrmanage-feed.rsa.pub
```

- [ ] In **usrmanage → Settings → Environments → feed-publish**, configure the required reviewer rule with an authorized reviewer.
- [ ] In that environment, store `OPKG_FEED_SECRET_KEY`, `OPKG_FEED_PUBLIC_KEY`, `APK_FEED_SECRET_KEY`, `APK_FEED_PUBLIC_KEY`, and `FEED_DEPLOY_KEY`. The latter is the write deploy key for the packages repository.
- [ ] Confirm the environment holds all five values before removing any repository-level copies. Preserve the existing signing keys during the move so router trust does not change.
- [ ] Settings → Actions → Workflow permissions: Read and write
- [ ] Do **not** commit private keys (see `.gitignore`)

## Pre-release

- [ ] Check that `feed-publish` has the required-reviewer rule and the five environment secrets. Confirm that the deployment policy permits both release tags and manual dispatch from the default branch. The GitHub Actions run should pause for reviewer approval before `build-publish` starts.
- [ ] `./scripts/smoke-host.sh`
- [ ] Theme + i18n tests green
- [ ] `PKG_MAINTAINER` / Apache-2.0 SPDX present
- [ ] Docs link binary feed URL
- [ ] Re-check `peaceiris/actions-gh-pages` latest release and that
      `.github/workflows/publish-packages.yml` still SHA-pins that tag
      (the step holds `FEED_DEPLOY_KEY`; Dependabot version updates are off)

## After tag

- [ ] Workflow green
- [ ] Pages shows `24.10/`, `25.12/all/` (historical `23.05/` may remain)
- [ ] Release assets present for both packages
