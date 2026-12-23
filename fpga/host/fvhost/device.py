"""The register map of rtl/common/fv_core.sv as Python calls."""
import time
from dataclasses import asdict, dataclass, field

MAGIC, PROJECT_ID, BUILD_ID, MEAS, MEAS_COUNT, MEAS_WINDOW, TIMEOUTS = 0x00, 0x04, 0x08, 0x10, 0x14, 0x18, 0x1C
CTRL, STATUS, LIMIT, HOLD, CYCLES, NEV, EVENTS = 0x100, 0x104, 0x108, 0x10C, 0x110, 0x118, 0x200
MAIN_MHZ = 250.0        # clk_main_a0 is fixed on F2


class FvError(RuntimeError):
    pass


@dataclass
class RunResult:
    status: str                             # done, error, watchdog, stopped
    cycles: int
    events: list = field(default_factory=list)

    def as_dict(self):
        return asdict(self)


class Device:
    def __init__(self, transport, project_id):
        self.t = transport
        magic, pid = self.t.read(MAGIC), self.t.read(PROJECT_ID)
        if magic != 0x46563031 or pid != project_id:
            raise FvError(f"wrong design: magic {magic:#010x}, project {pid:#010x}, expected {project_id:#010x}")
        self.build_id = self.t.read(BUILD_ID)
        self.reset()
        self.nev = self.t.read(NEV)

    def read64(self, addr):
        low = self.t.read(addr)             # the low word latches the high word
        return low | self.t.read(addr + 4) << 32

    def reset(self):
        self.t.write(CTRL, 2)
        self.t.write(HOLD, 1)
        self.t.write(HOLD, 0)
        self.check_bus()

    def check_bus(self):
        """After an access timed out, everything since then is in doubt: only a clock reset recovers it."""
        n = self.t.read(TIMEOUTS)
        if n:
            raise FvError(f"{n} register accesses timed out: is clk_dut running?")

    def set_clock(self, mhz):
        self.t.set_dut_clock(mhz)
        self.t.write(TIMEOUTS, 0)
        self.reset()

    def dut_mhz(self, timeout=2.0):
        """clk_dut frequency measured on the chip against the 250 MHz shell clock."""
        self.t.write(MEAS, 1)
        end = time.monotonic() + timeout
        while self.t.read(MEAS) & 1:
            if time.monotonic() > end:
                raise FvError("the clock measurement does not finish")
        before = self.t.read(MEAS_COUNT)
        self.check_bus()
        if self.t.read(STATUS) == 0xDEADC10C:
            raise FvError("clk_dut is stopped")
        return before * MAIN_MHZ / self.t.read(MEAS_WINDOW)

    def start(self, max_cycles):
        self.t.write(LIMIT, max_cycles)
        self.t.write(CTRL, 1)

    def finish(self, timeout=60.0):
        end = time.monotonic() + timeout
        while (s := self.t.read(STATUS)) & 1:
            if time.monotonic() > end:
                self.t.write(CTRL, 2)
                raise FvError(f"the run did not finish within {timeout} s")
        self.check_bus()
        status = "error" if s & 4 else "done" if s & 2 else "watchdog" if s & 8 else "stopped"
        return RunResult(status, self.read64(CYCLES), [self.read64(EVENTS + 8 * i) for i in range(self.nev)])

    def run(self, max_cycles, timeout=60.0, check=True):
        """max_cycles is the watchdog, 0 = none. With check, anything but a clean end raises FvError."""
        self.start(max_cycles)
        r = self.finish(timeout)
        if check and r.status != "done":
            raise FvError(f"the run ended with status {r.status} after {r.cycles} cycles")
        return r

    def close(self):
        self.t.close()
