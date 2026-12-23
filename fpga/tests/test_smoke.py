"""Shared framework and smoke design, on the simulator by default or on an F2 card with FV_TARGET=f2.

    python3 -m unittest discover -s tests            simulator, needs Verilator
    FV_TARGET=f2 sudo -E python3 -m unittest ...     F2 instance with the smoke AFI loaded
"""
import os
import random
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "host"))
from fvhost import Device, F2Transport, FvError, SimTransport, signature  # noqa: E402

ON_F2 = os.environ.get("FV_TARGET") == "f2"
SEED = int(os.environ.get("FV_SEED", "1"))
PROJECT = 0x534D4F4B
A, B, LEN, STALL, TR_COUNT, SIG = 0x1000, 0x1004, 0x1008, 0x100C, 0x1010, 0x1014
ACC = 0x101C
X, Y, TRACE = 0x2000, 0x4000, 0x8000
DEPTH = 1024
M32 = 0xFFFFFFFF


def setUpModule():
    if ON_F2:
        return
    src = sorted(map(str, [*(ROOT / "rtl/common").glob("*.sv"), *(ROOT / "rtl/smoke").glob("*.sv")]))
    env = dict(os.environ, VERILATOR_FLAGS="-GMEAS_LOG2=10")
    subprocess.run([str(ROOT / "sim/build.sh"), "smoke_top", str(ROOT / "build/sim/smoke"), *src], check=True, env=env)


def connect(seed=SEED):
    t = F2Transport() if ON_F2 else SimTransport(ROOT / "build/sim/smoke/simv", seed)
    return Device(t, PROJECT)


class SmokeTest(unittest.TestCase):
    def setUp(self):
        self.d = connect()
        self.t = self.d.t
        self.addCleanup(lambda: self.d.close())
        self.rng = random.Random(SEED)

    def run_axpb(self, n, stall=False, a=None, b=None):
        d, t, rng = self.d, self.t, self.rng
        a = rng.getrandbits(32) if a is None else a
        b = rng.getrandbits(32) if b is None else b
        x = [rng.getrandbits(32) for _ in range(n)]
        t.write_block(X, x)
        for reg, v in ((A, a), (B, b), (LEN, n), (STALL, int(stall))):
            t.write(reg, v)
        r = d.run(max_cycles=100000)
        y = [(a * v + b) & M32 for v in x]
        self.assertEqual(r.status, "done")
        self.assertEqual(t.read_block(Y, n), y)
        self.assertEqual(t.read(TR_COUNT), n)
        self.assertEqual(t.read(SIG) | t.read(SIG + 4) << 32, signature((i, v) for i, v in enumerate(y)))
        got = t.read_block(TRACE, 2 * min(n, 64))
        self.assertEqual(got, [w for i, v in enumerate(y[:64]) for w in (i, v)])
        # n words, one stall after every third, and a fixed start-up and pipeline length
        stalls = (n - 1) // 3 if stall else 0
        self.assertEqual(r.cycles, n + stalls + 5)
        self.assertEqual(r.events, [n, stalls, sum(v & 1 for v in y), 3 * r.cycles])
        return r

    def test_identity_and_scratch(self):
        for v in (0, M32, 0x5A5AA5A5):
            self.t.write(0x0C, v)
            self.assertEqual(self.t.read(0x0C), v)
        self.assertEqual(self.t.read(0x3C), 0xDEADBEEF)
        self.d.set_clock(125)
        self.assertEqual(self.t.read(0x10C), 0)          # Device releases the reset ...
        self.t.set_dut_clock(125)
        self.assertEqual(self.t.read(0x10C), 1)          # ... which the hardware starts with
        self.assertEqual(self.t.read(0x3F0), 0xDEADBEEF)

    def test_memories(self):
        for base in (X, Y):
            data = [self.rng.getrandbits(32) for _ in range(DEPTH)]
            self.t.write_block(base, data)
            order = self.rng.sample(range(DEPTH), 100)
            self.assertEqual([self.t.read(base + 4 * i) for i in order], [data[i] for i in order])
            self.assertEqual(self.t.read_block(base, DEPTH), data)

    def test_each_access_runs_once(self):
        for mhz in (63, 250, 400) if not ON_F2 else (63, 250):
            self.d.set_clock(mhz)
            total = 0
            for _ in range(200):
                v = self.rng.getrandbits(32)
                self.t.write(ACC, v)
                total = (total + v) & M32
            self.assertEqual(self.t.read(ACC), total)

    def test_clock_measurement(self):
        for mhz in (63, 125, 250, 400) if not ON_F2 else (63, 125, 200, 250):
            self.d.set_clock(mhz)
            for _ in range(2):
                self.assertAlmostEqual(self.d.dut_mhz(), mhz, delta=0.01 * mhz)

    def test_compute(self):
        for n in (1, 2, 3, 4, 5, 63, DEPTH):
            for stall in (False, True):
                with self.subTest(n=n, stall=stall):
                    self.run_axpb(n, stall)
        self.run_axpb(16, a=M32, b=M32)
        self.run_axpb(16, a=0, b=0)

    def test_clock_ratios(self):
        for mhz in (62.5, 125, 100, 250, 300, 400) if not ON_F2 else (63, 125, 200, 250):
            with self.subTest(mhz=mhz):
                self.d.set_clock(mhz)
                self.run_axpb(100, True)

    def test_errors_and_watchdog(self):
        d, t = self.d, self.t
        for n in (0, DEPTH + 1):
            t.write(LEN, n)
            r = d.run(max_cycles=1000, check=False)
            self.assertEqual((r.status, r.cycles), ("error", 1))
            with self.assertRaises(FvError):
                d.run(max_cycles=1000)
        t.write(LEN, DEPTH)
        r = d.run(max_cycles=100, check=False)
        self.assertEqual((r.status, r.cycles), ("watchdog", 100))
        self.run_axpb(20)                                # and it recovers

    def test_dut_reset(self):
        self.t.write(A, 7)
        self.d.reset()
        self.assertEqual(self.t.read(A), 0)
        self.run_axpb(5)

    @unittest.skipIf(ON_F2, "stops the clock, simulator only")
    def test_dead_clock(self):
        d, t = self.d, self.t
        t.write(A, 11)
        t.set_dut_period_ps(0)
        t0 = t.main_cycles()
        self.assertEqual(t.read(A), 0xDEADC10C)
        self.assertLess((t.main_cycles() - t0) * 0.004, 8)          # us, the limit of the shell
        self.assertEqual(t.read(0x00), 0x46563031)                  # still identifies itself
        self.assertGreaterEqual(t.read(0x1C), 1)
        with self.assertRaises(FvError):
            d.dut_mhz()
        d.set_clock(125)
        self.assertEqual(t.read(0x1C), 0)
        self.run_axpb(10)

    @unittest.skipIf(ON_F2, "random timing, simulator only")
    def test_random_timing(self):
        for seed in range(2, 12):
            with self.subTest(seed=seed):
                self.d.close()
                self.d = connect(seed)
                self.t = self.d.t
                self.t.set_dut_period_ps(self.rng.randrange(2200, 40000))
                for _ in range(5):
                    self.run_axpb(self.rng.randrange(1, 60), self.rng.random() < 0.5)


if __name__ == "__main__":
    unittest.main()
