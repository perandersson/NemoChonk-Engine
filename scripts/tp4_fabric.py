#!/usr/bin/env python3
"""Detect the ConnectX-7 RoCE fabric layout for NemoChonk Flash TP=2/TP=4.

Reads ranked `node_inventory` output on stdin and prints a shell-friendly plan:

  topo mesh|ring|unsupported
  rails N                                         (ring only)
  ring <rank> <cw> <ccw> <cw_devs> <ccw_devs>     (ring only; comma-separated HCA devices)
  nfs <worker> <server_ip> <client_ip>            (ring only; CX7 NFS endpoint for that worker)
  route <rank> <dest_cidr> <via_ip>               (ring only; L3 hop for the rank opposite rank 0)
  forward <rank> <if_a> <if_b>                    (ring only; relay FORWARD between those ifaces)
  rank <rank> <default_iface> <hcas> <gid>        (mesh only)
  peer <worker_rank> <ip>                         (mesh only; rank 0 -> worker CX7 address)
  missing <a> <b>                                 (unsupported only)

Topology rules:
  * mesh: every rank pair shares at least one IPv4 RoCE subnet.
  * ring: TP=4 and the shared-subnet graph is a single 4-node cycle. Each adjacency
    may have one or two RoCE links (rails), ordered consistently by subnet on both
    endpoints. Extra links beyond two are ignored.
"""

import argparse
import ipaddress
import sys


def parse_inventory(lines, ranks):
    nodes = {r: [] for r in ranks}
    default = {}
    pci_groups = {}
    for raw in lines:
        fields = raw.split()
        if not fields or not fields[0].isdigit():
            continue
        rank = int(fields[0])
        if rank not in nodes:
            continue
        rest = fields[1:]
        if not rest:
            continue
        if rest[0] == "default" and len(rest) >= 2:
            default[rank] = rest[1]
            continue
        if rest[0] == "pci" and len(rest) >= 3:
            pci_groups[(rank, rest[1])] = rest[2]
            continue
        if len(rest) != 4:
            continue
        dev, hca, cidr, gid = rest
        try:
            iface = ipaddress.ip_interface(cidr)
        except ValueError:
            continue
        if iface.version != 4:
            continue
        nodes[rank].append((dev, hca, iface, None if gid == "-" else gid))
    return nodes, default, pci_groups


def pair_links(nodes, a, b):
    """Return matched links sorted by subnet: [(network, entry_on_a, entry_on_b)]."""
    by_net_a = {}
    for entry in nodes.get(a, []):
        by_net_a.setdefault(entry[2].network, []).append(entry)
    by_net_b = {}
    for entry in nodes.get(b, []):
        by_net_b.setdefault(entry[2].network, []).append(entry)

    links = []
    for network in set(by_net_a) & set(by_net_b):
        left = sorted(by_net_a[network], key=lambda e: (e[0], str(e[2].ip)))[0]
        right = sorted(by_net_b[network], key=lambda e: (e[0], str(e[2].ip)))[0]
        links.append((network, left, right))
    links.sort(key=lambda item: (int(item[0].network_address), item[0].prefixlen))
    return links


def build_edge_map(nodes, ranks):
    edge_map = {}
    for i, a in enumerate(ranks):
        for b in ranks[i + 1:]:
            links = pair_links(nodes, a, b)
            if links:
                edge_map[(a, b)] = links
    return edge_map


def find_ring(ranks, edge_map):
    """Return (cycle_order, rails) for a single 4-node cycle, else None."""
    if len(ranks) != 4:
        return None
    adj = {r: set() for r in ranks}
    for a, b in edge_map:
        adj[a].add(b)
        adj[b].add(a)
    if any(len(adj[r]) != 2 for r in ranks):
        return None

    seen = set()
    stack = [ranks[0]]
    while stack:
        cur = stack.pop()
        if cur in seen:
            continue
        seen.add(cur)
        stack.extend(adj[cur] - seen)
    if seen != set(ranks):
        return None

    order = [0]
    prev, cur = 0, min(adj[0])
    while cur != 0:
        order.append(cur)
        nxt = [x for x in sorted(adj[cur]) if x != prev]
        if len(nxt) != 1:
            return None
        prev, cur = cur, nxt[0]
        if len(order) > 4:
            return None
    if len(order) != 4:
        return None

    edge_lens = []
    for i in range(4):
        a, b = order[i], order[(i + 1) % 4]
        edge_lens.append(len(edge_map[(min(a, b), max(a, b))]))
    rails = min(2, min(edge_lens))
    if rails < 1:
        return None
    return order, rails


def emit_mesh(nodes, default, ranks, edge_map):
    print("topo mesh")
    for r in ranks:
        # Preserve ALL HCAs whose IPv4 subnet matches any other rank (including
        # dual-rail switched clusters where two CX7 ports share one /24 subnet).
        peer_nets = set()
        for other in ranks:
            if other == r:
                continue
            for entry in nodes.get(other, []):
                peer_nets.add(entry[2].network)
        hcas, gids = [], set()
        for entry in nodes.get(r, []):
            if entry[2].network in peer_nets:
                if entry[1] not in hcas:
                    hcas.append(entry[1])
                if entry[3]:
                    gids.add(entry[3])
        gid = next(iter(gids)) if len(gids) == 1 else "-"
        print("rank", r, default.get(r, "-"), ",".join(hcas) or "-", gid)

    r0_nets = {entry[2].network for entry in nodes.get(0, [])}
    for other in ranks:
        if other == 0:
            continue
        ips = [entry[2].ip for entry in nodes.get(other, []) if entry[2].network in r0_nets]
        if ips:
            print("peer", other, min(ips))


def ip_on_network(nodes, rank, network):
    for dev, _hca, iface, _gid in nodes.get(rank, []):
        if iface.network == network:
            return str(iface.ip), dev
    return None, None


def first_shared_network(edge_map, a, b):
    links = edge_map.get((min(a, b), max(a, b))) or []
    if not links:
        return None
    return links[0][0]


def emit_ring_nfs(nodes, ranks, edge_map, order):
    """Print CX7 NFS endpoints for a switchless ring.

    Rank 0's two neighbors mount rank 0 directly. The opposite rank has no
    shared CX7 subnet with rank 0, so it reaches rank 0 through rank 0's CW
    neighbor: spark0 -> sparkCW, spark0 -> sparkCCW, sparkCW -> opposite.
    """
    if 0 not in ranks or len(order) != 4:
        return False
    cw = order[1]
    ccw = order[-1]
    opposite = next((r for r in order if r not in (0, cw, ccw)), None)
    if opposite is None:
        return False

    emitted = []
    for worker in ranks:
        if worker == 0:
            continue
        if worker != opposite:
            net = first_shared_network(edge_map, 0, worker)
            if net is None:
                return False
            server_ip, _ = ip_on_network(nodes, 0, net)
            client_ip, _ = ip_on_network(nodes, worker, net)
            if not server_ip or not client_ip:
                return False
            emitted.append(("nfs", worker, server_ip, client_ip))
            continue

        net_r0 = first_shared_network(edge_map, 0, cw)
        net_opp = first_shared_network(edge_map, cw, opposite)
        if net_r0 is None or net_opp is None:
            return False
        server_ip, _ = ip_on_network(nodes, 0, net_r0)
        relay_to_r0, relay_if_r0 = ip_on_network(nodes, cw, net_r0)
        relay_to_opp, relay_if_opp = ip_on_network(nodes, cw, net_opp)
        client_ip, _ = ip_on_network(nodes, opposite, net_opp)
        if not all((server_ip, relay_to_r0, relay_if_r0, relay_to_opp, relay_if_opp, client_ip)):
            return False
        emitted.append(("nfs", opposite, server_ip, client_ip))
        emitted.append(("route", opposite, str(net_r0), relay_to_opp))
        emitted.append(("route", 0, str(net_opp), relay_to_r0))
        emitted.append(("forward", cw, relay_if_opp, relay_if_r0))

    if len([row for row in emitted if row[0] == "nfs"]) != len(ranks) - 1:
        return False
    for row in emitted:
        print(*row)
    return True


def emit_ring(nodes, ranks, edge_map, pci_groups):
    found = find_ring(ranks, edge_map)
    if not found:
        return False
    order, rails = found
    edge_keys = []
    for i, r in enumerate(order):
        nxt = order[(i + 1) % 4]
        edge_keys.append((min(r, nxt), max(r, nxt)))

    def pick_links(edge_idx, flipped):
        links = edge_map[edge_keys[edge_idx]][:rails]
        if flipped:
            links = list(reversed(links))
        return links

    def rank_dev(rank_id, key, link):
        return link[1][1] if rank_id == key[0] else link[2][1]

    # Heavy rails are CW rail 0 and CCW rail 1. On hosts where two HCAs
    # share one PCIe uplink, keep those two heavy rails on different uplinks.
    best_flips = None
    best_bad = None
    if all(len(edge_map[key]) >= rails for key in edge_keys):
        for mask in range(1 << len(edge_keys)):
            flips = [(mask >> i) & 1 for i in range(len(edge_keys))]
            bad = 0
            for i, r in enumerate(order):
                cw_links = pick_links(i, flips[i])
                ccw_links = pick_links((i - 1) % 4, flips[(i - 1) % 4])
                cw_heavy = rank_dev(r, edge_keys[i], cw_links[0])
                ccw_heavy = rank_dev(r, edge_keys[(i - 1) % 4], ccw_links[-1])
                g1 = pci_groups.get((r, cw_heavy))
                g2 = pci_groups.get((r, ccw_heavy))
                if g1 and g2 and g1 == g2:
                    bad += 1
            if best_bad is None or bad < best_bad:
                best_bad = bad
                best_flips = flips
        flips = best_flips or [0] * len(edge_keys)
    else:
        flips = [0] * len(edge_keys)

    rows = []
    for i, r in enumerate(order):
        cw = order[(i + 1) % 4]
        ccw = order[(i - 1) % 4]
        cw_links = pick_links(i, flips[i])
        ccw_links = pick_links((i - 1) % 4, flips[(i - 1) % 4])
        cw_devs = [rank_dev(r, edge_keys[i], link) for link in cw_links]
        ccw_devs = [rank_dev(r, edge_keys[(i - 1) % 4], link) for link in ccw_links]
        if len(set(cw_devs)) != len(cw_devs) or len(set(ccw_devs)) != len(ccw_devs):
            return False
        rows.append((r, cw, ccw, ",".join(cw_devs), ",".join(ccw_devs)))

    print("topo ring")
    print("rails", rails)
    for row in rows:
        print("ring", *row)
    return emit_ring_nfs(nodes, ranks, edge_map, order)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ranks", nargs="+", type=int, required=True)
    parser.add_argument("--want", choices=("auto", "mesh", "ring"), default="auto")
    args = parser.parse_args()
    ranks = args.ranks
    nodes, default, pci_groups = parse_inventory(sys.stdin, ranks)
    edge_map = build_edge_map(nodes, ranks)

    mesh_ok = all(
        edge_map.get((min(a, b), max(a, b)))
        for i, a in enumerate(ranks)
        for b in ranks[i + 1:]
    )
    ring_ok = find_ring(ranks, edge_map) is not None

    if args.want == "mesh":
        chosen = "mesh" if mesh_ok else "unsupported"
    elif args.want == "ring":
        chosen = "ring" if ring_ok else "unsupported"
    else:
        chosen = "mesh" if mesh_ok else ("ring" if ring_ok else "unsupported")

    if chosen == "mesh":
        emit_mesh(nodes, default, ranks, edge_map)
        return 0
    if chosen == "ring" and emit_ring(nodes, ranks, edge_map, pci_groups):
        return 0

    print("topo unsupported")
    for i, a in enumerate(ranks):
        for b in ranks[i + 1:]:
            if not edge_map.get((min(a, b), max(a, b))):
                print("missing", a, b)
    return 0


if __name__ == "__main__":
    sys.exit(main())
