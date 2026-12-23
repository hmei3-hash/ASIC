"""How the host reaches a design: the same calls for the simulator and for an F2 card."""
import subprocess
from pathlib import Path


class Transport:
    #: "simulated" or "measured": goes into every result file, so the two never get mixed up
    evidence = ""

    def read(self, addr):
        raise NotImplementedError

    def write(self, addr, data):
        raise NotImplementedError

    def read_block(self, addr, n):
        return [self.read(addr + 4 * i) for i in range(n)]

    def write_block(self, addr, words):
        for i, w in enumerate(words):
            self.write(addr + 4 * i, w)

    def set_dut_clock(self, mhz):
        """Request a clk_dut frequency. Resets the design. Measure what came out with Device.dut_mhz()."""
        raise NotImplementedError

    def close(self):
        pass


class SimTransport(Transport):
    """Talks to a simulation server built by sim/build.sh."""
    evidence = "simulated"
    CHUNK = 256         # requests in flight, so that neither pipe can fill up

    def __init__(self, simv, seed=1):
        self.p = subprocess.Popen([str(Path(simv)), str(seed)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  text=True, bufsize=1 << 16)

    def _send(self, text):
        self.p.stdin.write(text)

    def _recv(self):
        self.p.stdin.flush()
        line = self.p.stdout.readline()
        if not line:
            raise RuntimeError(f"the simulator stopped, exit code {self.p.wait()}")
        return line.strip()

    def read(self, addr):
        self._send(f"R {addr:x}\n")
        return int(self._recv(), 16)

    def write(self, addr, data):
        self._send(f"W {addr:x} {data & 0xFFFFFFFF:x}\n")

    def read_block(self, addr, n):
        out = []
        for base in range(0, n, self.CHUNK):
            k = min(self.CHUNK, n - base)
            self._send("".join(f"R {addr + 4 * (base + i):x}\n" for i in range(k)))
            out += [int(self._recv(), 16) for _ in range(k)]
        return out

    def set_dut_clock(self, mhz):
        self.set_dut_period_ps(round(1e6 / mhz))
        self._send("Z\n")

    def set_dut_period_ps(self, ps):
        """0 stops the clock. Does not reset the design."""
        self._send(f"C {ps}\n")

    def idle(self, main_cycles):
        self._send(f"I {main_cycles:x}\n")

    def main_cycles(self):
        self._send("T\n")
        return int(self._recv())

    def close(self):
        if self.p.poll() is None:
            self.p.stdin.close()
            code = self.p.wait(timeout=60)
            self.p.stdout.close()
            if code != 0:
                raise RuntimeError(f"the simulator reported an error, exit code {code}")


class F2Transport(Transport):
    """OCL BAR of an F2 slot, through the Python bindings of the AWS FPGA SDK."""
    evidence = "measured"
    APP_PF, BAR0 = 0, 0

    def __init__(self, slot=0):
        from fpga_clkgen_wrapper import FpgaClkgen      # built on the instance by the SDK
        from fpga_pci_wrapper import FpgaPCI
        self.slot = slot
        self.pci = FpgaPCI()
        self.clk = FpgaClkgen()
        self.bar = self.pci.pci_attach(slot, self.APP_PF, self.BAR0, 0)
        self.clk.deassert_resets(slot)                  # the generated clocks start in reset

    def read(self, addr):
        return self.pci.pci_peek(self.bar, addr)

    def write(self, addr, data):
        self.pci.pci_poke(self.bar, addr, data & 0xFFFFFFFF)

    def set_dut_clock(self, mhz):
        # clk_dut is clk_extra_b0, whole MHz only. The call always sets all four groups; the other
        # three are not used here. The last argument must be 0: with 1 the SDK ignores the
        # frequencies and goes back to those of the build.
        if mhz != int(mhz):
            raise ValueError(f"the F2 clock generator takes whole MHz, not {mhz}")
        self.clk.set_dynamic(self.slot, 125, int(mhz), 200, 250, 0)

    def close(self):
        self.pci.pci_detach(self.bar)
