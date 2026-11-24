# Getting LibreNMS past OpenShift's security model

OpenShift admits every pod against a **Security Context Constraint** (SCC).
The default, `restricted-v2`, runs containers as a random high UID, drops
every capability and blocks privilege escalation. Images built for
OpenShift (MariaDB, Redis and the UBI-based sim in this repo) are fine with
that. The upstream `librenms/librenms` image isn't, and this page covers
what it actually needs and how that was worked out.

The tests below ran the stock `librenms/librenms:26.11.0` image under
Docker on arm64, with flags that mimic what each SCC setting does to a
container.

## 1. It needs root

Under `restricted-v2`'s random UID, the image exits straight away:

```
s6-overlay-suexec: fatal: child failed with exit code 100
preinit: fatal: wrong permissions on /run for a gid 0 setup
```

s6-overlay, the image's init system, must start as root. It then drops
each service to the `librenms` user itself. So the SCC needs
`runAsUser: RunAsAny`, as `anyuid` has.

## 2. Root alone isn't enough: fping

As root, with only CRI-O's default capabilities (`CHOWN DAC_OVERRIDE FSETID
FOWNER SETGID SETUID SETPCAP NET_BIND_SERVICE KILL`), the web UI comes up
healthy, but ping checks fail:

```
exec /usr/sbin/fping: operation not permitted
```

`fping` ships with a **file capability** (`cap_net_raw=ep`). If the
container's capability bounding set doesn't include `NET_RAW`, the kernel
refuses to exec the binary at all. CRI-O, unlike Docker, doesn't grant
`NET_RAW` by default.

## 3. The matrix

Running fping as the `librenms` user, the way the poller does:

| # | NET_RAW | Privilege escalation | `ping_group_range` sysctl | Result |
|---|---|---|---|---|
| 1 | yes | allowed | off (CRI-O default) | works: file capability grants NET_RAW |
| 2 | yes | **blocked** | off | `can't create socket` |
| 3 | no | blocked | on | `unable to exec fping: Operation not permitted` |
| 4 | no | allowed | on | `unable to exec fping: Operation not permitted` |
| 5 | no | blocked | off | `unable to exec fping: Operation not permitted` |
| 6 | yes | **blocked** | **on** | **works: unprivileged ICMP socket** |

"Blocked" here means `allowPrivilegeEscalation: false`, which sets the
kernel's `no_new_privs` flag. That flag makes exec ignore file
capabilities, so in row 2 fping runs but can't open a raw socket.

Row 6 is the tightest option that works. `net.ipv4.ping_group_range` lets
ordinary processes open ICMP datagram sockets, fping falls back to those,
and `NET_RAW` only has to be in the bounding set so the exec succeeds.
Kubernetes counts that sysctl as *safe*, since it's per network namespace,
so pods can set it without any extra SCC permission.

A trap is hiding in this test. Docker sets `ping_group_range` wide open by
default, so a quick `docker run` test passes for the wrong reason. The
matrix sets the sysctl explicitly in every row.

## 4. The SCC

[`base/cluster/scc.yaml`](../base/cluster/scc.yaml) is `anyuid`, plus
`NET_RAW` in `allowedCapabilities`, with `allowPrivilegeEscalation: false`.
Each pod then asks only for what it needs:

| Pod | Runs as | Adds | Sysctl |
|---|---|---|---|
| librenms (web) | root | `NET_RAW` (pings before adding a device) | `ping_group_range` |
| librenms-dispatcher | root | `NET_RAW` (ping checks) | `ping_group_range` |
| librenms-snmptrapd | root | none (port 162 only needs `NET_BIND_SERVICE`) | none |
| librenms-syslog | root | none | none |
| mariadb, redis, edge-router | random UID | none, all dropped | none (`restricted-v2`) |

Before writing the manifests, all four LibreNMS roles were run under
exactly these settings. The web UI served, the dispatcher polled a device,
a trap became an event, and a syslog line reached the database.

### How the SCC is granted

- **Through RBAC, not the SCC's `users` list.** A Role in the namespace
  grants `use` on this one SCC to the `librenms` service account.
  ([`base/app/rbac.yaml`](../base/app/rbac.yaml))
- **`openshift.io/required-scc: librenms` on each LibreNMS pod.** Without
  it, OpenShift picks the most restrictive SCC the pod *validates* against.
  The trap and syslog pods ask for no extra capabilities, so if they
  didn't also set `runAsUser: 0`, they'd be admitted under `restricted-v2`
  and crash-loop on the s6 error above. The annotation makes a mismatch
  fail at admission, with a clear message, instead.

### Pod Security Admission

OpenShift also runs upstream Pod Security Admission, and `NET_RAW` is
outside the `baseline` profile. The namespace turns off OpenShift's automatic
label sync and sets `enforce: privileged`, so the SCC is the only thing
deciding. It also sets `warn: baseline`, so `oc apply` shows what would
have failed.

## Going further

- **Drop `NET_RAW` entirely.** Build a derived image that removes fping's
  file capability (`setcap -r /usr/sbin/fping`). With the sysctl set, fping
  then uses ICMP datagram sockets and no longer needs `NET_RAW` to exec.
  That was tested by hand: it works with no `NET_RAW`, `no_new_privs` on,
  and the sysctl. A BuildConfig like the sim's could build it, leaving an
  SCC that is `anyuid` with escalation blocked.
- **Trim the default capabilities.** Root with the full CRI-O default set
  is more than s6 probably needs. Use `requiredDropCapabilities` to remove
  them one at a time and see what breaks.
- **Tighten the proxy trust.** `APP_TRUSTED_PROXIES: "*"` is acceptable only
  because the web Service is cluster-internal. Find the router's source
  address on your cluster and set it.
