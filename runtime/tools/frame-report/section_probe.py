"""Small Windows section benchmark. No game files or persistent settings are used."""
import ctypes as c
from ctypes import wintypes as w
from statistics import median
import sys
from time import perf_counter_ns

MIB = 1 << 20
SIZE = 96 * MIB
PAGE = 64 * 1024
SEC_COMMIT = 0x08000000
SEC_RESERVE = 0x04000000
MEM_COMMIT = 0x1000
PAGE_READWRITE = 4
FILE_MAP_WRITE = 2


class Performance(c.Structure):
    _fields_ = ([("cb", w.DWORD)]
                + [(key, c.c_size_t) for key in (
                    "CommitTotal", "CommitLimit", "CommitPeak", "PhysicalTotal", "PhysicalAvailable",
                    "SystemCache", "KernelTotal", "KernelPaged", "KernelNonpaged", "PageSize")]
                + [(key, w.DWORD) for key in ("HandleCount", "ProcessCount", "ThreadCount")])


def checked(value, function, args):
    if not value:
        raise c.WinError(c.get_last_error())
    return value


def bind(dll, name, result, *types):
    fn = getattr(dll, name)
    fn.restype = result
    fn.argtypes = types
    fn.errcheck = checked
    return fn


def main():
    if sys.platform != "win32" or c.sizeof(c.c_void_p) != 8:
        sys.exit("Run this probe on 64-bit Windows with 64-bit Python.")
    kernel = c.WinDLL("kernel32", use_last_error=True)
    ptr, size = c.c_void_p, c.c_size_t
    info = bind(kernel, "K32GetPerformanceInfo", w.BOOL, c.POINTER(Performance), w.DWORD)
    create = bind(kernel, "CreateFileMappingW", w.HANDLE, w.HANDLE, ptr, w.DWORD, w.DWORD, w.DWORD, w.LPCWSTR)
    view = bind(kernel, "MapViewOfFile", ptr, w.HANDLE, w.DWORD, w.DWORD, w.DWORD, size)
    commit = bind(kernel, "VirtualAlloc", ptr, ptr, size, w.DWORD, w.DWORD)
    unmap = bind(kernel, "UnmapViewOfFile", w.BOOL, ptr)
    close = bind(kernel, "CloseHandle", w.BOOL, w.HANDLE)
    p = Performance(cb=c.sizeof(Performance))

    def committed():
        info(c.byref(p), p.cb)
        if (p.CommitLimit - p.CommitTotal) * p.PageSize < SIZE * 4 or p.PhysicalAvailable * p.PageSize < SIZE * 4:
            sys.exit("Insufficient free memory for the probe.")
        return p.CommitTotal * p.PageSize

    def trial(kind, used, step):
        start = committed()
        t0 = perf_counter_ns()
        handle = create(-1, None, PAGE_READWRITE | kind, 0, SIZE, None)
        try:
            a = view(handle, FILE_MAP_WRITE, 0, 0, SIZE)
            try:
                b = view(handle, FILE_MAP_WRITE, 0, 0, SIZE)
                try:
                    t1 = perf_counter_ns()
                    mapped = committed()
                    t2 = perf_counter_ns()
                    if kind == SEC_RESERVE:
                        for off in range(0, used, step):
                            commit(a + off, min(used - off, step), MEM_COMMIT, PAGE_READWRITE)
                    t3 = perf_counter_ns()
                    used_commit = committed()
                    # One write per 64 KiB slice, read through the other view.
                    for off in range(0, used, PAGE):
                        value = 1 + (off // PAGE) % 251
                        c.c_ubyte.from_address(a + off).value = value
                        if c.c_ubyte.from_address(b + off).value != value:
                            raise RuntimeError("Aliased views disagree")
                    return ((mapped - start) / MIB, (used_commit - start) / MIB, (t1 - t0 + t3 - t2) / 1000)
                finally:
                    unmap(b)
            finally:
                unmap(a)
        finally:
            close(handle)

    print("96 MiB section, two views. System-wide commit deltas in MiB. Medians of 15 alternating runs.")
    print("Used MiB    Mode             On map    After commit    Setup + commit (us)")
    for used in (24 * MIB, 48 * MIB, SIZE):
        modes = [("whole", SEC_COMMIT, SIZE), ("reserve-batch", SEC_RESERVE, used),
                 ("reserve-64KiB", SEC_RESERVE, PAGE)]
        samples = {name: [] for name, *_ in modes}
        for i in range(16):
            for name, kind, step in modes[i % 3:] + modes[:i % 3]:
                row = trial(kind, used, step)
                if i:
                    samples[name].append(row)
        for name, rows in samples.items():
            first, final, cost = map(median, zip(*rows))
            print(f"{used // MIB:8d}    {name:15} {first:7.2f} {final:15.2f} {cost:22.1f}")


if __name__ == "__main__":
    main()
