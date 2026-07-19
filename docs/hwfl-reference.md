# hwfl dependency

[hwfl](https://github.com/aische/hwfl) is the workflow library this server
drives (`Hwfl.Driver`, `Observer`, run-store). It is **not on Hackage**
yet.

## Local layout

`cabal.project` path-depends on a sibling checkout:

```text
parent/
  hwfl/          # https://github.com/aische/hwfl
  hwfl-server/   # this repo
```

Clone both next to each other, then build from `hwfl-server`:

```bash
cd ..
git clone https://github.com/aische/hwfl.git
git clone https://github.com/aische/hwfl-server.git
cd hwfl-server
cabal build
```
