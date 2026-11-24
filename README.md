# LibreNMS on OpenShift

[LibreNMS](https://www.librenms.org) network monitoring, deployed to
OpenShift with GitOps: Argo CD keeps the cluster in step with this repo. It
includes a simulated router to monitor, so it works on a laptop with no
network gear.

It's a learning project, built so that the parts OpenShift makes awkward
are the parts worth learning: getting a root-only image past Security
Context Constraints, and getting UDP traps and syslog into a cluster whose
ingress only speaks HTTP.

```
  browser ── HTTPS ──▶ Route ──▶ librenms (web UI)
                                     │
                        librenms-dispatcher ── SNMP, ping ──▶ edge-router (snmpsim)
                                     │                             │
                              mariadb, redis                       │ traps, syslog
                                                                   ▼
                        librenms-snmptrapd  (UDP 162)  ◀───────────┤
                        librenms-syslog     (UDP 514)  ◀───────────┘

  All in namespace librenms. The four LibreNMS pods share one PVC (/data),
  and only they get the librenms SCC.
```

## What's in it

| Concept | Where |
|---|---|
| GitOps with OpenShift GitOps (Argo CD), least-privilege bootstrap | [`bootstrap/`](bootstrap) |
| A custom SCC, granted through RBAC, with the reasoning | [`base/cluster/scc.yaml`](base/cluster/scc.yaml), [`docs/security.md`](docs/security.md) |
| Routes, edge TLS, and why traps and syslog can't use them | [`base/app/librenms.yaml`](base/app/librenms.yaml), [`docs/networking.md`](docs/networking.md) |
| In-cluster image builds: BuildConfig and ImageStream | [`base/app/edge-router.yaml`](base/app/edge-router.yaml), [`images/snmpsim/`](images/snmpsim) |
| StatefulSet, PVCs, Secrets kept out of Git | [`base/app/mariadb.yaml`](base/app/mariadb.yaml), `make secrets` |
| Headless Services, source-IP preservation, MetalLB | [`docs/networking.md`](docs/networking.md), [`overlays/sno/`](overlays/sno) |
| Kustomize base and overlays per environment | [`base/`](base), [`overlays/`](overlays) |

## Quick start: OpenShift Local on a Mac

You need [OpenShift Local](https://developers.redhat.com/products/openshift-local/overview)
(CRC), a free Red Hat developer account for its pull secret, and `oc`
(`crc oc-env` puts it on your PATH). Apple Silicon is fine: every image
here is multi-arch.

1. **Size the VM.** The defaults are too small for OpenShift, Argo CD and
   seven pods.

   ```console
   $ crc config set memory 14336
   $ crc config set cpus 6
   $ crc config set disk-size 60
   $ crc setup && crc start
   $ eval $(crc oc-env)
   $ oc login -u kubeadmin https://api.crc.testing:6443   # password from `crc console --credentials`
   ```

2. **Install Argo CD** and let it manage this repo. Fork the repo first if
   you want to push changes, and update `repoURL` in
   [`bootstrap/application.yaml`](bootstrap/application.yaml) and the
   BuildConfig's `uri` to match.

   ```console
   $ make gitops    # OpenShift GitOps operator, ~3 min
   $ make secrets   # random DB password, created outside Git
   $ make app       # Argo CD takes it from here
   ```

   Watch it sync with `make status`, or in the Argo CD UI: `make gitops`
   prints the URL, and `oc -n openshift-gitops extract
   secret/openshift-gitops-cluster --to=-` prints the `admin` password. The first start takes a few
   minutes: the sim image builds, and LibreNMS runs its database
   migrations before the other pods start.

3. **Set up LibreNMS.**

   ```console
   $ make admin       # prints a login
   $ make configure   # enables syslog, adds edge-router as a device
   $ make url
   ```

4. **Make something happen.**

   ```console
   $ make trap                       # Ethernet5 linkDown → event on edge-router
   $ make trap STATE=up
   $ make syslog MSG="%LINK-3-UPDOWN: Interface Ethernet2, changed state to down"
   ```

   Port graphs fill in after a couple of 5-minute polls. The uplink averages
   about 360 Mb/s in.

Not using Argo CD? `make secrets apply` deploys the same manifests directly.

## Single Node OpenShift

For a homelab box running SNO or OKD, use the `sno` overlay. It puts trap
and syslog intake on LAN addresses from MetalLB, so real devices can send
to it.

```console
$ $EDITOR platform/metallb/config/metallb.yaml   # pick a free address range
$ make metallb
$ make gitops secrets
$ make app OVERLAY=sno
$ oc -n librenms get svc librenms-snmptrapd librenms-syslog   # your EXTERNAL-IPs
```

## Layout

| Path | What it is |
|---|---|
| [`bootstrap/gitops/`](bootstrap/gitops) | GitOps operator Subscription, and the narrow ClusterRole that lets Argo CD create the namespace and SCC |
| [`bootstrap/application.yaml`](bootstrap/application.yaml) | The Argo CD Application: the only thing applied by hand |
| [`base/cluster/`](base/cluster) | Namespace and SCC (cluster-scoped, kept out of the namespace transformer) |
| [`base/app/`](base/app) | Everything else: MariaDB, Redis, the four LibreNMS roles, the sim |
| [`overlays/crc/`](overlays/crc), [`overlays/sno/`](overlays/sno) | Per-environment differences: only how UDP intake is exposed |
| [`platform/metallb/`](platform/metallb) | MetalLB install and L2 address pool, for SNO |
| [`images/snmpsim/`](images/snmpsim) | The sim's Containerfile, generated SNMP data, and trap and syslog senders |
| [`docs/`](docs) | [Security](docs/security.md) and [networking](docs/networking.md) write-ups |

## Things that will bite you

- **Docker Hub rate limits.** LibreNMS, MariaDB and Redis come from Docker
  Hub, which limits anonymous pulls. Repeatedly recreating the cluster can
  hit the limit. Add Docker Hub credentials to the cluster's global pull
  secret if it does.
- **The sim builds from GitHub,** not your working copy. Local edits to
  `images/snmpsim/` need `make sim-build` (or a push, plus `oc start-build
  snmpsim`). Until the first build finishes, `edge-router` sits in
  `ImagePullBackOff`, then starts by itself.
- **`make configure` needs edge-router running.** LibreNMS pings and
  queries a device before adding it.
- **Deleting the Application deletes the data.** Its finalizer cascades to
  the PVCs. `make destroy` does exactly that.
- **One node only, as written.** The four LibreNMS pods share a
  ReadWriteOnce volume, which means one node, not one pod. See the comment
  in [`base/app/librenms.yaml`](base/app/librenms.yaml).
- **snmptrapd accepts any community,** as the upstream image is
  configured. Fine in a lab, not on a network you don't trust.

## Licence

MIT. LibreNMS is GPLv3 and isn't redistributed here; the manifests pull
the upstream image.
