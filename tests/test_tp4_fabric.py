#!/usr/bin/env python3
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "tp4_fabric.py"


def inv(rank, links, mgmt=None, default="mgmt0", master_ok=True):
    lines = [f"{rank} default {default}"]
    if mgmt:
        lines.append(f"{rank} mgmtip {mgmt}")
    if master_ok:
        lines.append(f"{rank} master ok")
        lines.append(f"{rank} bootdev {default} wireless")
    for dev, hca, cidr, gid in links:
        lines.append(f"{rank} {dev} {hca} {cidr} {gid}")
    return lines


def run_plan(lines, ranks=(0, 1, 2, 3), want="auto"):
    cmd = [sys.executable, str(SCRIPT), "--ranks", *map(str, ranks), "--want", want]
    proc = subprocess.run(cmd, input="\n".join(lines) + "\n", text=True, capture_output=True)
    if proc.returncode != 0:
        raise AssertionError(f"planner failed: {proc.stderr}")
    out = {}
    for line in proc.stdout.splitlines():
        fields = line.split()
        out.setdefault(fields[0], []).append(fields[1:])
    return out


def ring_lines():
    # Same 4-node switchless ring layout as the cluster validation fixture:
    # 0-1 on 10.20.40/41, 1-2 on 42/43, 2-3 on 44/45, 3-0 on 46/47; two HCAs per direction.
    per_rank = {
        0: [("eth0", "mlx5_0", "10.20.40.11/24", "3"),
            ("eth1", "mlx5_1", "10.20.46.11/24", "3"),
            ("eth2", "mlx5_2", "10.20.41.11/24", "3"),
            ("eth3", "mlx5_3", "10.20.47.11/24", "3")],
        1: [("eth0", "mlx5_0", "10.20.42.12/24", "3"),
            ("eth1", "mlx5_1", "10.20.40.12/24", "3"),
            ("eth2", "mlx5_2", "10.20.43.12/24", "3"),
            ("eth3", "mlx5_3", "10.20.41.12/24", "3")],
        2: [("eth0", "mlx5_0", "10.20.44.13/24", "3"),
            ("eth1", "mlx5_1", "10.20.42.13/24", "3"),
            ("eth2", "mlx5_2", "10.20.45.13/24", "3"),
            ("eth3", "mlx5_3", "10.20.43.13/24", "3")],
        3: [("eth0", "mlx5_0", "10.20.46.14/24", "3"),
            ("eth1", "mlx5_1", "10.20.44.14/24", "3"),
            ("eth2", "mlx5_2", "10.20.47.14/24", "3"),
            ("eth3", "mlx5_3", "10.20.45.14/24", "3")],
    }
    lines = []
    for r in range(4):
        lines += inv(r, per_rank[r], mgmt=f"192.0.2.{21 if r == 0 else [0, 214, 46, 189][r]}")
    return lines


class FabricPlannerTest(unittest.TestCase):
    def test_switchless_ring(self):
        plan = run_plan(ring_lines())
        self.assertEqual(plan["topo"], [["ring"]])
        self.assertEqual(plan["rails"], [["2"]])
        rows = {int(f[0]): f for f in plan["ring"]}
        self.assertEqual(rows[0], ["0", "1", "3", "mlx5_0,mlx5_2", "mlx5_1,mlx5_3"])
        self.assertEqual(rows[1], ["1", "2", "0", "mlx5_0,mlx5_2", "mlx5_1,mlx5_3"])
        self.assertEqual(rows[2], ["2", "3", "1", "mlx5_0,mlx5_2", "mlx5_1,mlx5_3"])
        self.assertEqual(rows[3], ["3", "0", "2", "mlx5_0,mlx5_2", "mlx5_1,mlx5_3"])
        nfs = {int(f[0]): f[1:] for f in plan["nfs"]}
        self.assertEqual(nfs[1], ["10.20.40.11", "10.20.40.12"])
        self.assertEqual(nfs[3], ["10.20.46.11", "10.20.46.14"])
        self.assertEqual(nfs[2], ["10.20.40.11", "10.20.42.13"])
        self.assertEqual(plan["route"], [["2", "10.20.40.0/24", "10.20.42.12"],
                                         ["0", "10.20.42.0/24", "10.20.40.12"]])
        self.assertEqual(plan["forward"], [["1", "eth0", "eth1"]])

    def test_pci_parent_rail_flip(self):
        # On rank 0 the baseline heavy rails (CW edge 0 rail 0 = mlx5_0 and
        # CCW edge 3 rail 1 = mlx5_3) share a PCIe parent. Flipping edge 0
        # moves both heavy rails of rank 0 onto different parents.
        lines = ring_lines()
        parents = {
            (0, "mlx5_0"): "pci-a",
            (0, "mlx5_3"): "pci-a",
            (0, "mlx5_1"): "pci-b",
            (0, "mlx5_2"): "pci-c",
            (1, "mlx5_0"): "pci-d",
            (1, "mlx5_1"): "pci-e",
            (1, "mlx5_2"): "pci-f",
            (1, "mlx5_3"): "pci-g",
            (2, "mlx5_0"): "pci-h",
            (2, "mlx5_1"): "pci-i",
            (2, "mlx5_2"): "pci-j",
            (2, "mlx5_3"): "pci-k",
            (3, "mlx5_0"): "pci-l",
            (3, "mlx5_1"): "pci-m",
            (3, "mlx5_2"): "pci-n",
            (3, "mlx5_3"): "pci-o",
        }
        for (rank, hca), parent in sorted(parents.items()):
            lines.append(f"{rank} pci {hca} {parent}")
        plan = run_plan(lines)
        self.assertEqual(plan["topo"], [["ring"]])
        rows = {int(f[0]): f for f in plan["ring"]}
        # Edge 0 is flipped, so rank 0 and rank 1 reverse their edge 0 device order.
        self.assertEqual(rows[0], ["0", "1", "3", "mlx5_2,mlx5_0", "mlx5_1,mlx5_3"])
        self.assertEqual(rows[1], ["1", "2", "0", "mlx5_0,mlx5_2", "mlx5_3,mlx5_1"])
        self.assertEqual(rows[2], ["2", "3", "1", "mlx5_0,mlx5_2", "mlx5_1,mlx5_3"])
        self.assertEqual(rows[3], ["3", "0", "2", "mlx5_0,mlx5_2", "mlx5_1,mlx5_3"])

    def test_permuted_ring_neighbors(self):
        # Ring order 0-2-1-3-0: rank labels do not follow the physical cable order.
        lines = []
        nodes = {
            0: [("a", "hca0a", "10.0.1.1/24", "3"), ("b", "hca0b", "10.0.4.1/24", "3")],
            1: [("a", "hca1a", "10.0.2.1/24", "3"), ("b", "hca1b", "10.0.3.1/24", "3")],
            2: [("a", "hca2a", "10.0.1.2/24", "3"), ("b", "hca2b", "10.0.2.2/24", "3")],
            3: [("a", "hca3a", "10.0.3.2/24", "3"), ("b", "hca3b", "10.0.4.2/24", "3")],
        }
        for r in range(4):
            lines += inv(r, nodes[r], mgmt=f"192.0.2.{r + 1}", master_ok=(r == 0))
        plan = run_plan(lines)
        self.assertEqual(plan["topo"], [["ring"]])
        self.assertEqual(plan["rails"], [["1"]])
        rows = {int(f[0]): f for f in plan["ring"]}
        self.assertEqual(rows[0][1:3], ["2", "3"])
        self.assertEqual(rows[2][1:3], ["1", "0"])
        self.assertEqual(rows[1][1:3], ["3", "2"])
        self.assertEqual(rows[3][1:3], ["0", "1"])
        nfs = {int(f[0]): f[1:] for f in plan["nfs"]}
        # CW neighbor of rank 0 is rank 2, so the opposite rank 1 relays through rank 2.
        self.assertEqual(nfs[2], ["10.0.1.1", "10.0.1.2"])
        self.assertEqual(nfs[3], ["10.0.4.1", "10.0.4.2"])
        self.assertEqual(nfs[1], ["10.0.1.1", "10.0.2.1"])
        self.assertEqual(plan["route"], [["1", "10.0.1.0/24", "10.0.2.2"],
                                         ["0", "10.0.2.0/24", "10.0.1.2"]])
        self.assertEqual(plan["forward"], [["2", "b", "a"]])

    def test_mesh_existing_behavior(self):
        # Full switched mesh: every pair shares one CX7 subnet.
        pairs = [(0, 1), (0, 2), (0, 3), (1, 2), (1, 3), (2, 3)]
        ip_by_rank = {r: [] for r in range(4)}
        for idx, (a, b) in enumerate(pairs):
            base = 10 + idx
            ip_by_rank[a].append(("dev", f"hca{idx}a", f"10.{base}.0.1/24", "3"))
            ip_by_rank[b].append(("dev", f"hca{idx}b", f"10.{base}.0.2/24", "3"))
        lines = []
        for r in range(4):
            lines += inv(r, ip_by_rank[r], mgmt=f"192.0.2.{r + 1}")
        plan = run_plan(lines)
        self.assertEqual(plan["topo"], [["mesh"]])
        peers = {int(f[0]): f[1] for f in plan["peer"]}
        self.assertEqual(peers, {1: "10.10.0.2", 2: "10.11.0.2", 3: "10.12.0.2"})
        rows = {int(f[0]): f for f in plan["rank"]}
        self.assertEqual(rows[0], ["0", "mgmt0", "hca0a,hca1a,hca2a", "3"])
        self.assertEqual(rows[3], ["3", "mgmt0", "hca2b,hca4b,hca5b", "3"])

    def test_mesh_dual_rail_single_subnet_keeps_both_hcas(self):
        # Switched dual-rail cluster where both CX7 ports on every node share one /24 subnet.
        lines = []
        for r in range(4):
            lines += inv(
                r,
                [
                    ("enp1s0f0np0", f"rocep1s0f0", f"10.80.0.{10 + r}/24", "3"),
                    ("enp1s0f1np1", f"rocep1s0f1", f"10.80.0.{20 + r}/24", "3"),
                ],
                mgmt=f"192.168.1.{10 + r}",
            )
        plan = run_plan(lines)
        self.assertEqual(plan["topo"], [["mesh"]])
        rows = {int(f[0]): f for f in plan["rank"]}
        for r in range(4):
            self.assertEqual(rows[r], [str(r), "mgmt0", "rocep1s0f0,rocep1s0f1", "3"])
        peers = {int(f[0]): f[1] for f in plan["peer"]}
        self.assertEqual(peers, {1: "10.80.0.11", 2: "10.80.0.12", 3: "10.80.0.13"})

    def test_unsupported_disconnected(self):
        lines = []
        for r in range(4):
            lines += inv(r, [("dev", f"hca{r}", f"10.0.{r}.1/24", "3")], mgmt="192.0.2.1")
        plan = run_plan(lines)
        self.assertEqual(plan["topo"], [["unsupported"]])

    def test_explicit_mesh_rejects_ring(self):
        plan = run_plan(ring_lines(), want="mesh")
        self.assertEqual(plan["topo"], [["unsupported"]])


if __name__ == "__main__":
    unittest.main()
