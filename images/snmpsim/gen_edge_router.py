#!/usr/bin/env python3
"""Generate data/edge-router.snmprec, the fake router snmpsim serves.

Edit IFACES and re-run; CI fails if the committed file is stale.
snmpsim needs rows in OID order, so this asserts it.
"""
from pathlib import Path

IFACES = [  # name, alias, speed (Mb/s), up, average in/out bytes per second
    ("Ethernet1", "uplink: core-1 Et7", 10000, True, 45_000_000, 12_000_000),
    ("Ethernet2", "access: office switch", 1000, True, 6_000_000, 18_000_000),
    ("Ethernet3", "access: wifi AP", 1000, True, 2_500_000, 9_000_000),
    ("Ethernet4", "access: printers", 1000, True, 40_000, 15_000),
    ("Ethernet5", "spare", 1000, False, 0, 0),
]


def counter(tag, bps):
    if not bps:
        return f"{tag}|0"
    # Cumulative: each read adds bps * elapsed seconds, plus a sine wobble of
    # up to 30 seconds' worth, so a 5-minute poll sees roughly +/-10%.
    return f"{tag}:numeric|cumulative=1,wrap=1,rate=1,offset={bps},scale={bps * 30},function=sin"


rows = [
    ("1.3.6.1.2.1.1.1.0", "4|snmpsim edge-router: 1 x 10G uplink, 4 x 1G access"),
    ("1.3.6.1.2.1.1.2.0", "6|1.3.6.1.4.1.8072.3.2.10"),
    ("1.3.6.1.2.1.1.3.0", "67:numeric|rate=100"),
    ("1.3.6.1.2.1.1.4.0", "4|noc@example.net"),
    ("1.3.6.1.2.1.1.5.0", "4|edge-router"),
    ("1.3.6.1.2.1.1.6.0", "4|lab rack 1"),
    ("1.3.6.1.2.1.1.7.0", "2|6"),
    ("1.3.6.1.2.1.2.1.0", f"2|{len(IFACES)}"),
]

# IF-MIB ifTable (1.3.6.1.2.1.2.2.1), column by column.
if_table = {
    1: lambda i, f: f"2|{i}",  # ifIndex
    2: lambda i, f: f"4|{f[0]}",  # ifDescr
    3: lambda i, f: "2|6",  # ifType: ethernetCsmacd
    4: lambda i, f: "2|9214",  # ifMtu
    5: lambda i, f: f"66|{min(f[2] * 1_000_000, 4294967295)}",  # ifSpeed
    6: lambda i, f: f"4x|02005e0000{i:02x}",  # ifPhysAddress
    7: lambda i, f: "2|1" if f[3] else "2|2",  # ifAdminStatus
    8: lambda i, f: "2|1" if f[3] else "2|2",  # ifOperStatus
    10: lambda i, f: counter(65, f[4]),  # ifInOctets
    13: lambda i, f: "65|0",  # ifInDiscards
    14: lambda i, f: "65|0",  # ifInErrors
    16: lambda i, f: counter(65, f[5]),  # ifOutOctets
    19: lambda i, f: "65|0",  # ifOutDiscards
    20: lambda i, f: "65|0",  # ifOutErrors
}
for col, fn in if_table.items():
    for i, f in enumerate(IFACES, 1):
        rows.append((f"1.3.6.1.2.1.2.2.1.{col}.{i}", fn(i, f)))

# IF-MIB ifXTable (1.3.6.1.2.1.31.1.1.1): names, 64-bit counters, aliases.
ifx_table = {
    1: lambda i, f: f"4|{f[0]}",  # ifName
    6: lambda i, f: counter(70, f[4]),  # ifHCInOctets
    10: lambda i, f: counter(70, f[5]),  # ifHCOutOctets
    15: lambda i, f: f"66|{f[2]}",  # ifHighSpeed
    18: lambda i, f: f"4|{f[1]}",  # ifAlias
}
for col, fn in ifx_table.items():
    for i, f in enumerate(IFACES, 1):
        rows.append((f"1.3.6.1.2.1.31.1.1.1.{col}.{i}", fn(i, f)))


def oid_key(row):
    return tuple(int(x) for x in row[0].split("."))


assert rows == sorted(rows, key=oid_key), "rows out of OID order"
out = Path(__file__).parent / "data" / "edge-router.snmprec"
out.write_text("".join(f"{oid}|{val}\n" for oid, val in rows))
