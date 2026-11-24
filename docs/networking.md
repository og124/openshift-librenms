# Networking notes

A monitoring system is a network application in the strict sense: it
cares about the source addresses of packets, not just whether they arrive.
That runs into several Kubernetes defaults that HTTP apps never notice.

## Routes are HTTP-only

An OpenShift **Route** is the HAProxy-based ingress router: HTTP, HTTPS
with edge or re-encrypt TLS, or TLS passthrough (routed by SNI). It doesn't
carry raw TCP, and it can't carry UDP. So:

| Traffic | Port | Gets in through |
|---|---|---|
| Web UI | 443 → 8000 | Route `librenms`, edge TLS |
| SNMP traps | UDP 162 | Service `librenms-snmptrapd` |
| Syslog | UDP 514 | Service `librenms-syslog` |
| SNMP polling (outbound) | UDP 161/1161 | nothing to configure; pods can send anywhere |

On CRC those Services are ClusterIP (in-cluster only). The SNO overlay
makes them `type: LoadBalancer`, with MetalLB handing out addresses on
your LAN.

## LibreNMS matches traps and syslog by source IP

Neither path authenticates the sender in any useful way. snmptrapd here
runs with `disableAuthorization yes`, which accepts any community. LibreNMS
looks up the packet's **source address** in its device list, and if it
finds nothing it logs and drops the event:

```
[WARNING] Could not find device for trap {"trap_text":"...
UDP: [192.168.97.4]:36015->[192.168.97.6]:162
SNMPv2-MIB::snmpTrapOID.0 SNMPv2-MIB::coldStart.0
```

So every network hop between a device and the snmptrapd pod has to keep
the source address intact.

### `externalTrafficPolicy: Local`

A `LoadBalancer` or `NodePort` Service defaults to
`externalTrafficPolicy: Cluster`, which lets any node accept the packet and
forward it to a pod on any node. To get the reply back the same way, the
node **SNATs** the packet to its own address. Every trap then appears to
come from the node.

`Local` only delivers to pods on the node that received the packet, and
leaves the source address alone. On a single node there's no downside.
On a multi-node cluster, MetalLB in L2 mode announces the address from a
node that runs a matching pod.
([`overlays/sno/udp-intake-loadbalancer.yaml`](../overlays/sno/udp-intake-loadbalancer.yaml))

### Why CRC can't take traps from your LAN

OpenShift Local on macOS runs the cluster in a VM behind user-mode
networking (gvproxy). Ports reach the VM through a userspace proxy that
opens new connections, so the original source address is gone before
OpenShift sees the packet. That's why the CRC overlay doesn't expose UDP
intake at all. The simulated router sends traps and syslog from inside the
cluster instead.

## The simulated router uses a headless Service

`edge-router` is a Service with `clusterIP: None`, so its DNS name
resolves straight to the pod IP. Two reasons:

1. **ClusterIPs don't answer ping.** A ClusterIP is a virtual address that
   exists only as load-balancing rules for the Service's listed ports. ICMP
   echo to it goes nowhere. Pointed at a ClusterIP, LibreNMS's ping check
   would fail and mark the device down, even with SNMP working.
2. **Source address matching.** Traps sent from the edge-router pod arrive
   from its pod IP, and LibreNMS resolved `edge-router` to that same IP,
   so the trap matches the device.

Pod-to-pod and pod-to-ClusterIP traffic inside the cluster is not SNATed
by OVN-Kubernetes. That's why `make trap` produces a real interface event
rather than a "could not find device" warning.

If the edge-router pod restarts, it gets a new IP. LibreNMS resolves the
hostname again on the next poll, so it recovers on its own.

## Next steps

- **NetworkPolicy.** Default-deny the namespace, then allow only what each
  pod needs: the router to the web UI, the LibreNMS pods to MariaDB and
  Redis, and UDP 162/514 inbound. Ingress from the router needs a
  namespace selector matching
  `network.openshift.io/policy-group: ingress`.
- **MetalLB in BGP mode.** Peer MetalLB with FRR, VyOS or a real router and
  advertise the trap and syslog addresses as /32s. Then check the routes
  on the router.
- **Real devices.** On SNO, point a switch's `snmp-server host` and
  `logging host` at the LoadBalancer addresses. For a virtual one,
  [ceos-gnmi-lab](https://github.com/og124/ceos-gnmi-lab) has cEOS switches
  that speak SNMP too.
- **Record a real walk.** `snmpsim-record-commands` (installed in the sim
  image) captures a walk from real gear as a `.snmprec` file. Drop it into
  `images/snmpsim/data/` and the sim serves it under a community named
  after the file.
