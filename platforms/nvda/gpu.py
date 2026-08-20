"""Functional (non-HDL) model of an NVIDIA GPU.

Companion to sm.vhdl / asic.vhdl, which sketch the chip *structure*; this
models *behavior*: a CUDA-like launch API, the grid -> block -> warp
hierarchy, SIMT execution with divergence, per-block shared memory with a
meaningful syncthreads, the tensor-core MMA, and coalesced global access.

Purely functional: correct results, concepts as functions. No cycle
counting, latency, L1/L2 hit-miss, or occupancy modeling. (On the real
chip L1/L2 sit between the SM and HBM; here HBM is one flat coherent pool.)

Run:  python platforms/nvda/gpu.py   (self-check, prints OK)
"""

WARP_SIZE = 32  # threads per warp (the SIMT group), the real value


def _norm2(d):
    """1D or 2D dim tuple -> (x, y)."""
    d = tuple(d)
    return d[0], (d[1] if len(d) > 1 else 1)


def coalesce_transactions(addrs, elem_bytes=4, line_bytes=128):
    """Group a warp's lane addresses by 128-byte cache line -> [(line, [lanes])].

    A functional property of the access pattern, not a timing model: an
    aligned warp load (32 x 4 B) spans one line = one memory transaction,
    a strided load spans up to 32 lines = up to 32 transactions.
    """
    lines = {}
    for lane, a in enumerate(addrs):
        lines.setdefault(a * elem_bytes // line_bytes, []).append(lane)
    return sorted(lines.items())


class HBM:
    """Global memory: one flat coherent pool, addressed in elements."""

    def __init__(self, size):
        self.data = [0] * size

    def load(self, addr):
        return self.data[addr]

    def store(self, addr, val):
        self.data[addr] = val

    def warp_load(self, base, n):
        """Consecutive warp access as one logical fetch (real HW coalesces it)."""
        return self.data[base:base + n]

    def warp_store(self, base, values):
        self.data[base:base + len(values)] = values


class Block:
    """One thread block, resident on one SM, with private shared memory."""

    def __init__(self, bidx, block_dim, gpu):
        self.bidx = bidx            # (bx, by)
        self.block_dim = block_dim  # (bx, by)
        self.gpu = gpu
        self.shared = {}    # committed smem, visible to every thread in the block
        self._pending = {}  # stores since the last syncthreads; not yet visible

    def sstore(self, addr, val):
        self._pending[addr] = val

    def sload(self, addr):
        # Only committed smem is visible: skip the barrier and you read stale data.
        return self.shared.get(addr, 0)

    def syncthreads(self, warp_id):
        """Block barrier: commit pending stores; all block threads resume together."""
        self.shared.update(self._pending)
        self._pending.clear()


class Warp:
    """A warp of up to 32 lanes running the kernel in lockstep (SIMT).

    Straight-line code runs on all active lanes together; a lane-dependent
    branch goes through branch(), which splits the lane mask, runs each
    side, and rejoins.
    """

    def __init__(self, gpu, block, warp_id):
        self.gpu = gpu
        self.block = block
        self.warp_id = warp_id
        n = block.block_dim[0] * block.block_dim[1]
        lo = warp_id * WARP_SIZE
        self.lanes = set(range(lo, min(lo + WARP_SIZE, n)))

    @property
    def nlanes(self):
        return len(self.lanes)

    def coord(self, lane):
        """lane (linear thread-in-block) -> (tx, ty, bx, by), row-major."""
        bx_dim = self.block.block_dim[0]
        return lane % bx_dim, lane // bx_dim, *self.block.bidx

    def gload(self, addr_per_lane):
        """SIMT global load; addresses aligned with sorted active lanes.

        A real warp issues this as one logical access, coalesced into
        cache-line transactions (see coalesce_transactions).
        """
        return [self.gpu.hbm.load(a) for a in addr_per_lane]

    def gstore(self, addr_per_lane, values):
        for a, v in zip(addr_per_lane, values):
            self.gpu.hbm.store(a, v)

    def sload(self, addr):
        """Shared-memory read: a scalar addr, or a per-lane list of addrs."""
        if isinstance(addr, int):
            return self.block.sload(addr)
        return [self.block.sload(a) for a in addr]

    def sstore(self, addr, val):
        """Shared-memory write: scalar (addr, val) or per-lane lists."""
        if isinstance(addr, int):
            self.block.sstore(addr, val)
        else:
            for a, v in zip(addr, val):
                self.block.sstore(a, v)

    def barrier(self):
        self.block.syncthreads(self.warp_id)

    def branch(self, cond_per_lane, then, else_):
        """Divergence: partition the active lanes, run each path on a
        sub-warp, rejoin. cond_per_lane is aligned with sorted active
        lanes; then/else_ receive the sub-warp holding only the lanes that
        took that path -- the hardware 'mask off divergent threads' behavior.
        """
        lanes = sorted(self.lanes)
        t = {l for l, c in zip(lanes, cond_per_lane) if c}
        f = {l for l, c in zip(lanes, cond_per_lane) if not c}
        if t:
            then(self._slice(t))
        if f:
            else_(self._slice(f))

    def _slice(self, lanes):
        sub = Warp(self.gpu, self.block, self.warp_id)
        sub.lanes = lanes
        return sub

    def mma(self, a_row, b_col):
        """Tensor-core primitive: inner-product MMA -> one accumulator.

        A real tensor core issues a much larger block MMA (e.g. m16n8k16);
        this is the same operation at the smallest scale.
        """
        return sum(x * y for x, y in zip(a_row, b_col))


class GPU:
    def __init__(self, hbm_size, num_sms=1024):
        self.hbm = HBM(hbm_size)
        self.num_sms = num_sms
        self.sm_of_block = {}  # block index -> SM; trace only, not a scheduler

    def launch(self, kernel, grid, block, *args):
        """CUDA-style launch: kernel[grid](block)(*args); dims are 1D or 2D."""
        gx, gy = _norm2(grid)
        bx_dim, by_dim = _norm2(block)
        nwarps = (bx_dim * by_dim) // WARP_SIZE
        sm = 0
        for by in range(gy):
            for bx in range(gx):
                self.sm_of_block[(bx, by)] = sm % self.num_sms
                sm += 1
                blk = Block((bx, by), (bx_dim, by_dim), self)
                for wid in range(nwarps):
                    kernel(Warp(self, blk, wid), *args)


# --- demo kernels (contract: def kernel(w: Warp, *args)) ------------------

def vec_add(w, a, b, c, n):
    """c[i] = a[i] + b[i]. 256-thread block = 8 warps on consecutive
    data, so every warp load/store is fully coalesced."""
    lanes = sorted(w.lanes)
    bx0 = w.block.bidx[0] * w.block.block_dim[0]
    idx = [bx0 + w.coord(l)[0] for l in lanes]
    va = w.gload([a + i if i < n else 0 for i in idx])
    vb = w.gload([b + i if i < n else 0 for i in idx])
    out = [(i, x + y) for i, x, y in zip(idx, va, vb) if i < n]
    w.gstore([c + i for i, _ in out], [v for _, v in out])


TILE = 16


def matmul(w, A, B, C, M, N, K, sync=True):
    """C = A @ B, tiled. Block (16,16) = 256 threads = 8 warps.

    Per k-tile: each lane loads one element of the A and B tiles from
    global into shared, syncthreads, then each lane accumulates its C
    element over the 16-wide tile with one mma, syncthreads before the
    shared tile is refilled for the next k-tile.
    """
    lanes = sorted(w.lanes)
    crd = [w.coord(l) for l in lanes]
    txs = [c[0] for c in crd]
    tys = [c[1] for c in crd]
    bx, by = w.block.bidx
    acc = [0] * len(lanes)
    for k0 in range(0, K, TILE):
        tile_addr = [tys[l] * TILE + txs[l] for l in lanes]
        w.sstore(tile_addr, w.gload([A + (by * TILE + tys[l]) * K + k0 + txs[l]
                                     for l in lanes]))  # As[ty, k]
        w.sstore(tile_addr, w.gload([B + (k0 + tys[l]) * K + bx * TILE + txs[l]
                                     for l in lanes]))  # Bs[k, tx]
        if sync:
            w.barrier()
        # one mma per lane: dot of its 16-wide A row and B column
        a_rows = [[w.sload(tys[l] * TILE + t) for t in range(TILE)] for l in lanes]
        b_cols = [[w.sload(t * TILE + txs[l]) for t in range(TILE)] for l in lanes]
        acc = [ac + w.mma(ar, bc) for ac, ar, bc in zip(acc, a_rows, b_cols)]
        if sync:
            w.barrier()
    w.gstore([C + (by * TILE + tys[l]) * N + bx * TILE + txs[l] for l in lanes], acc)


def diverge(w, out, log=None):
    """Even lanes: out[i] = 2*i; odd lanes: out[i] = -i, via warp.branch.
    log (optional list) collects the two sub-warp lane masks of warp 0."""
    lanes = sorted(w.lanes)
    bx0 = w.block.bidx[0] * w.block.block_dim[0]
    idx = [bx0 + w.coord(l)[0] for l in lanes]
    cond = [i % 2 == 0 for i in idx]

    def path(factor):
        def run(sub):
            sub_idx = [bx0 + sub.coord(l)[0] for l in sorted(sub.lanes)]
            sub.gstore([out + i for i in sub_idx], [factor * i for i in sub_idx])
            if log is not None and sub.warp_id == 0 and sub.block.bidx == (0, 0):
                log.append(sorted(sub.lanes))
        return run

    w.branch(cond, path(2), path(-1))


def _ref_matmul(A, B, M, N, K):
    C = [[0] * N for _ in range(M)]
    for i in range(M):
        for j in range(N):
            C[i][j] = sum(A[i][k] * B[k][j] for k in range(K))
    return C


if __name__ == "__main__":
    gpu = GPU(1 << 20, num_sms=1024)
    print(f"GPU: {gpu.num_sms} SMs, WARP_SIZE={WARP_SIZE}, "
          f"HBM={1 << 20} elements")

    # 1. vector add: grid (4), block (256) = 8 warps
    n = 1024
    a = [i * 3 + 1 for i in range(n)]
    b = [i * 7 - 2 for i in range(n)]
    for i in range(n):
        gpu.hbm.store(i, a[i])
        gpu.hbm.store(n + i, b[i])
    gpu.launch(vec_add, (4,), (256,), 0, n, 2 * n, n)
    c = [gpu.hbm.load(2 * n + i) for i in range(n)]
    assert c == [x + y for x, y in zip(a, b)], "vec_add result wrong"
    print(f"1. vector add  {n} elems, grid (4) block (256), coalesced: OK")

    # 2. coalescing: access-pattern property, no timing
    aligned = coalesce_transactions(list(range(32)))
    strided = coalesce_transactions([i * 32 for i in range(32)])
    print(f"2. coalescing   aligned warp load: {len(aligned)} transaction, "
          f"strided x32: {len(strided)} transactions (per 128 B line)")

    # 3. tiled matmul 32x32: grid (2,2), block (16,16); barrier is load-bearing
    M = N = K = 32
    A = [[(i * 7 + j * 3) % 11 for j in range(K)] for i in range(M)]
    B = [[(i * 5 + j * 2) % 13 for j in range(N)] for i in range(K)]
    a_off = 4 * n
    b_off = a_off + M * K
    c_off = b_off + K * N
    for i in range(M):
        for j in range(K):
            gpu.hbm.store(a_off + i * K + j, A[i][j])
            gpu.hbm.store(b_off + i * N + j, B[i][j])
    ref = [v for row in _ref_matmul(A, B, M, N, K) for v in row]

    gpu.launch(matmul, (2, 2), (16, 16), a_off, b_off, c_off, M, N, K, sync=False)
    bad = [gpu.hbm.load(c_off + i) for i in range(M * N)]
    assert bad != ref, "skipping syncthreads must break the matmul"
    gpu.launch(matmul, (2, 2), (16, 16), a_off, b_off, c_off, M, N, K, sync=True)
    got = [gpu.hbm.load(c_off + i) for i in range(M * N)]
    assert got == ref, "matmul result wrong"
    print(f"3. matmul {M}x{N}  grid (2,2) block (16,16) TILE={TILE}: OK "
          "(no syncthreads -> wrong, with barrier -> correct)")
    for bi in sorted(gpu.sm_of_block)[:4]:
        print(f"        block {bi} -> SM {gpu.sm_of_block[bi]}")

    # 4. divergence: one warp, even lanes vs odd lanes
    d_off = c_off + M * N
    log = []
    gpu.launch(diverge, (1,), (32,), d_off, log)
    dv = [gpu.hbm.load(d_off + i) for i in range(32)]
    assert dv == [2 * i if i % 2 == 0 else -i for i in range(32)], "divergence wrong"
    even, odd = log
    print(f"4. divergence  warp 0 split: {len(even)} even lanes {even[:3]}..., "
          f"{len(odd)} odd lanes {odd[:3]}..., rejoined to {WARP_SIZE}")

    print("OK")
