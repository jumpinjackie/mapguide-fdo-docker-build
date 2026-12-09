# Multi-server MapGuide fixture

Two MapGuide servers in one site — a site server and one support server — used to verify the
per-install internal server-to-server credential (`server/bin/systemcredential`) over the wire.

This is **not** a load-balanced deployment. The site-server/support-server split cannot serve more
than one request per cached resource
([the assessment](../docs/mapguide-load-balancing-assessment.md), section 9.1.1). Registration, the
admin port and the system credential are what this stack exercises; a rendering failure here is not
a load-balancing regression.

## What it proves

1. Both servers read the same credential file at startup (the installer creates it, so one image
   gives both containers the same value).
2. The site registers its services on the support server, and the support server registers on the
   site, using that credential. Each hop is a `RegisterServicesOnServers` call gated by
   `MgSecurityManager::Authenticate`.
3. Overwriting the support server's file with the pair that used to be compiled in makes the site
   refuse the registration.

## Prerequisites

- An installer in `artifacts/Release` (or `artifacts/Debug` with `--conf Debug`). The `ubuntu22`
  package is preferred when both it and the `generic` one are present:

  ```sh
  ./make_installer.sh ubuntu 22 Release
  ```

  The image build is what runs the installer's `post_install`, so this also verifies that the
  credential file is created, with two lines and mode `0600`.
- `docker` or `podman` with compose support (`docker compose` or `podman compose`). Every command
  goes through `container_engine.sh`'s `$DOCKER_CMD`.

## Usage

```sh
./dbs/loadbalanced/verify.sh              # build the image, run both phases, tear down
./dbs/loadbalanced/verify.sh --no-build   # reuse the image (fast rerun)
./dbs/loadbalanced/verify.sh --keep       # leave the stack up, support server restored
./dbs/loadbalanced/verify.sh --conf Debug # use artifacts/Debug
```

The image is rebuilt from the installer by default. Reusing a stale image would let the old
hard-coded pair pass, which is the one false positive this check must not produce. The first build
is slow; later runs are seconds if you pass `--no-build`.

## What it does

1. Builds `localhost/mapguide-verify:local` from `Dockerfile.mgserver` and the installer.
2. Starts `mg-site` (site server) and `mg-worker` (support server) on `172.28.0.0/24`, with fixed
   addresses and `extra_hosts`, so the reverse lookups `MgIpUtil` requires are local.
3. Waits for both servers to log `Loaded the internal system credential from systemcredential`.
4. Waits for a `RegisterServicesOnServers ... Success` entry in the worker's `Admin.log`. The
   registration timer is 60 s, so allow a couple of minutes.
5. Overwrites the worker's `systemcredential` with the former compiled-in pair, restarts the worker,
   and waits for a new `RegisterServicesOnServers ... Failure` entry in the site's `Admin.log`.
6. Tears the stack down (`--keep` leaves it running).

## Notes

- **The two servers must present the same file.** A multi-server site installed on two hosts gets
  two independent random files from the two installers; copy the site server's file to every other
  server. Until you do, registration fails closed with an authentication error (that is also what
  phase 5 measures).
- **The credential is read once per process.** Changing the file takes effect on the next server
  start, which is why phase 5 restarts the worker.
- **A non-loopback `MachineIp` binds `0.0.0.0`.** That is deliberate: the loopback-only bind applies
  to a single-node install (`MachineIp = 127.0.0.1`). Keep 2810–2812 on the compose network and do
  not publish them.
- **The site server writes its server list into `serverconfig.ini`.** `MgLoadBalanceManager` saves
  `[SupportServers]`/`SupportServer_<id>` when a server is added at runtime, so `server/bin` is
  writable in the image. The entrypoint pre-seeds the list instead, so a clean start registers
  without a client.
