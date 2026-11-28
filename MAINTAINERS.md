# Maintainers

This repository mirrors `contracts/` in Sapper's private monorepo. The monorepo is where the contracts are built and tested against the services that call them; this repository is the public copy.

Last synced from monorepo commit `a092cbedc4a13ddfdff8726decb09cdaddfa164f`.

## What maps where

| Here | Monorepo |
|---|---|
| `src/`, `test/`, `script/`, `vendor/` | `contracts/src/`, `contracts/test/`, `contracts/script/`, `contracts/vendor/` |
| `foundry.toml`, `soldeer.lock`, `remappings.txt`, `.gitignore` | the same files in `contracts/` |
| `deployments/4663.json` | `contracts/deployments/4663.json` (other deployment files stay private until they are real deployments) |
| `README.md`, `MAINTAINERS.md`, `LICENSE`, `.github/` | kept here |

## Syncing

From the root of this repository, with the monorepo checked out at the commit to publish:

```sh
rm -rf src test script vendor
git -C <monorepo> archive <commit> contracts/src contracts/test contracts/script contracts/vendor \
  contracts/foundry.toml contracts/soldeer.lock contracts/remappings.txt contracts/.gitignore \
  contracts/deployments/4663.json | tar -x --strip-components=1 -C .
forge soldeer install && forge test
```

Then update the commit above and the README if a contract was added or deployed.

A fix made here goes into the monorepo's `contracts/` in the same form, so the next sync carries it back unchanged.

## Releases

- `v1.0.0` is the source of the Robinhood Chain deployment in `deployments/4663.json`. It never moves.
- `main` is the code written for the Elysium release. Tag it when it is deployed, and add the deployment file in the same commit.
