-- ===========================================================================
-- WHAT THIS DOES
--   An SM partition is an instruction SCHEDULER. It does no arithmetic.
--   Each cycle it picks one of 16 warps and issues that warp's next
--   instruction, plus a 32-bit mask saying which threads execute it.
--
--   IN : new warps, decoded instructions, "unit free" / "result done" flags
--   OUT: instruction fetch requests, issued instruction + warp id + mask
--
--   fetch/decode <--> [ warp table -> pick path -> pick warp ] --> exec units
--                            ^______ done / predicate results _______|
--
--   WARP   = 32 threads that share one instruction issue
--   LANE   = one thread's position (0..31) within the warp
--   MASK   = one bit per lane, '1' = this thread takes part
-- ===========================================================================
-- Conceptual NVIDIA-style SM (Volta..Hopper control model), VHDL-2008.
-- Not RTL of any real chip. Public/reverse-engineered: 4 partitions, SIMT-32,
-- compiler-scheduled control bits, per-thread PC, BSSY/BSYNC.
-- Modelling assumptions: scheduler policy, min-PC path selection, port shapes.
-- Black boxes (ports only): I-cache/decode, RF + operand collectors, FUs, LSU.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package sm_pkg is
  constant N_PART  : positive := 4;
  constant N_WARP  : positive := 16;   -- per partition (64 per SM)
  constant N_LANE  : positive := 32;
  constant N_DEP   : positive := 6;    -- dependency barriers per warp
  constant N_CONV  : positive := 16;   -- convergence barriers B0..B15
  constant PC_W    : positive := 24;   -- instruction index, not byte address

  subtype mask_t is std_logic_vector(N_LANE-1 downto 0);
  subtype pc_t   is unsigned(PC_W-1 downto 0);
  subtype wid_t  is natural range 0 to N_WARP-1;

  type op_t is (OP_INT, OP_FP32, OP_FP64, OP_SFU, OP_TENSOR, OP_MEM,
                OP_BRA, OP_BSSY, OP_BSYNC, OP_BARSYNC, OP_EXIT);

  -- The scheduling half of a 128-bit SASS word, emitted by the compiler
  type ctrl_t is record
    stall     : natural range 0 to 15;         -- min cycles to next issue
    yield     : std_logic;                     -- prefer another warp
    wr_bar    : natural range 0 to 7;          -- 7 = none; freed at writeback
    rd_bar    : natural range 0 to 7;          -- 7 = none; freed at operand read
    wait_mask : std_logic_vector(N_DEP-1 downto 0);
  end record;

  type inst_t is record
    op      : op_t;
    guard   : natural range 0 to 7;            -- @Pn, 7 = PT
    guard_n : std_logic;                       -- @!Pn
    rd      : unsigned(7 downto 0);
    rs0, rs1, rs2 : unsigned(7 downto 0);
    conv    : natural range 0 to N_CONV-1;
    target  : pc_t;
    ctrl    : ctrl_t;
  end record;
end package;

---------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.sm_pkg.all;

entity sm_partition is
  port (
    clk, rst : in std_logic;
    -- warp launch (from block dispatcher)
    -- IN: start a warp in slot launch_wid, at address launch_pc,
    --     with the threads set in launch_mask
    launch_valid : in std_logic;
    launch_wid   : in wid_t;
    launch_pc    : in pc_t;
    launch_mask  : in mask_t;
    -- fetch + decode (black box)
    -- OUT if_req_*: "send me warp W's instruction at address PC"
    -- IN  if_rsp_*: the decoded instruction coming back (any latency)
    if_req_valid : out std_logic;
    if_req_wid   : out wid_t;
    if_req_pc    : out pc_t;
    if_rsp_valid : in  std_logic;
    if_rsp_wid   : in  wid_t;
    if_rsp_pc    : in  pc_t;
    if_rsp_inst  : in  inst_t;
    -- issue to operand collectors / FUs
    -- IN  fu_ready: one bit per unit type, '1' = can accept work
    -- OUT iss_*   : the main result: which warp, what, which threads
    fu_ready   : in  std_logic_vector(op_t'pos(OP_MEM) downto 0);
    iss_valid  : out std_logic;
    iss_wid    : out wid_t;
    iss_inst   : out inst_t;       -- operands: 3 x [32 lanes][32b]
    iss_mask   : out mask_t;
    -- dependency barrier releases
    -- IN: "operands have been read" (rd) / "result is written" (wr).
    --     Unblocks later instructions of that warp that wait on it.
    rd_rel_valid : in std_logic;
    rd_rel_wid   : in wid_t;
    rd_rel_bar   : in natural range 0 to N_DEP-1;
    wr_rel_valid : in std_logic;
    wr_rel_wid   : in wid_t;
    wr_rel_bar   : in natural range 0 to N_DEP-1;
    -- predicate writeback (ISETP etc.)
    -- IN: results of comparisons (true/false per thread), used by
    --     later if/branch instructions
    pw_valid : in std_logic;
    pw_wid   : in wid_t;
    pw_pred  : in natural range 0 to 6;
    pw_mask  : in mask_t;          -- lanes written
    pw_data  : in mask_t;
    -- BAR.SYNC, SM-wide
    -- Thread-block barrier (CUDA __syncthreads()):
    -- OUT "my warps are all waiting", IN "everyone is, continue"
    bar_arrived : out std_logic;   -- all resident warps are waiting
    resident    : out std_logic;
    bar_release : in  std_logic
  );
end entity;

architecture behav of sm_partition is
  type lane_pc_t   is array (0 to N_LANE-1) of pc_t;
  type lane_bar_t  is array (0 to N_LANE-1) of natural range 0 to N_CONV-1;
  type conv_t      is array (0 to N_CONV-1) of mask_t;
  type pred_t      is array (0 to 6) of mask_t;
  type dep_t       is array (0 to N_DEP-1) of natural range 0 to 63;

  type warp_t is record
    valid     : std_logic;
    pc        : lane_pc_t;     -- per-thread PC
    exited    : mask_t;
    in_bsync  : mask_t;        -- blocked at BSYNC
    bsync_id  : lane_bar_t;
    at_bar    : mask_t;        -- blocked at BAR.SYNC
    conv      : conv_t;        -- participation masks
    pred      : pred_t;        -- P0..P6
    dep       : dep_t;         -- outstanding count per dep barrier
    stall     : natural range 0 to 15;
    ib_valid  : std_logic;     -- 1-entry instruction buffer
    ib_pc     : pc_t;
    ib        : inst_t;
    if_busy   : std_logic;
  end record;

  type warp_arr_t is array (wid_t) of warp_t;
  type pc_vec_t   is array (wid_t) of pc_t;
  type mask_vec_t is array (wid_t) of mask_t;

  signal w         : warp_arr_t;
  signal cur_pc    : pc_vec_t;
  signal cur_mask  : mask_vec_t;
  signal eligible  : std_logic_vector(wid_t);
  signal sel_valid : std_logic;
  signal sel       : wid_t;
  signal last      : wid_t;
  signal yielded   : std_logic;

  function runnable(x : warp_t) return mask_t is
  begin
    return not (x.exited or x.in_bsync or x.at_bar);
  end function;

  function deps_clear(x : warp_t) return boolean is
  begin
    for b in 0 to N_DEP-1 loop
      if x.ib.ctrl.wait_mask(b) = '1' and x.dep(b) /= 0 then
        return false;
      end if;
    end loop;
    return true;
  end function;

  function unit_free(op : op_t; rdy : std_logic_vector) return boolean is
  begin
    if op_t'pos(op) > op_t'pos(OP_MEM) then
      return true;             -- control flow resolves in the scheduler
    end if;
    return rdy(op_t'pos(op)) = '1';
  end function;

begin

  -- Processes (1)-(6) are combinational: decide what happens this cycle.
  -- Process (7) is clocked: remember what happened.

  -- (1) Path selection: lowest PC among runnable lanes; mask = lanes there
  --     Threads of a warp may be at different addresses after an if/else.
  --     Only those at the same address can execute together.
  p_path : process(all)
    variable r, m : mask_t;
    variable lo   : pc_t;
  begin
    for i in wid_t loop
      r  := runnable(w(i));
      lo := (others => '1');
      for l in 0 to N_LANE-1 loop
        if r(l) = '1' and w(i).pc(l) < lo then lo := w(i).pc(l); end if;
      end loop;
      for l in 0 to N_LANE-1 loop
        m(l) := '1' when r(l) = '1' and w(i).pc(l) = lo else '0';
      end loop;
      cur_pc(i)   <= lo;
      cur_mask(i) <= m;
    end loop;
  end process;

  -- (2) Eligibility. No register scoreboard: only stall count + dep barriers
  --     A warp can issue if it has its instruction, is not stalling,
  --     is not waiting for an earlier result, and the unit is free.
  p_elig : process(all)
  begin
    for i in wid_t loop
      eligible(i) <= '1' when w(i).valid = '1'
                          and (or cur_mask(i)) = '1'
                          and w(i).ib_valid = '1'
                          and w(i).ib_pc = cur_pc(i)
                          and w(i).stall = 0
                          and deps_clear(w(i))
                          and unit_free(w(i).ib.op, fu_ready)
                     else '0';
    end loop;
  end process;

  -- (3) Warp scheduler: greedy on last warp, else round-robin
  --     Stay on the same warp while possible, otherwise take the next one.
  --     This is how memory latency is hidden: another warp runs meanwhile.
  p_sched : process(all)
    variable c : wid_t;
  begin
    sel_valid <= '0';
    sel       <= last;
    if eligible(last) = '1' and yielded = '0' then
      sel_valid <= '1';
    else
      for k in 1 to N_WARP loop
        c := (last + k) mod N_WARP;
        if eligible(c) = '1' then
          sel_valid <= '1';
          sel       <= c;
          exit;
        end if;
      end loop;
    end if;
  end process;

  -- (4) Issue: apply guard predicate
  --     Mask = threads on this path AND whose condition (@Pn) is true.
  --     Branch/sync/exit instructions are handled here, not sent out.
  p_issue : process(all)
    variable g : mask_t;
  begin
    g := (others => '1');
    if w(sel).ib.guard /= 7 then g := w(sel).pred(w(sel).ib.guard); end if;
    if w(sel).ib.guard_n = '1' then g := not g; end if;
    iss_wid   <= sel;
    iss_inst  <= w(sel).ib;
    iss_mask  <= cur_mask(sel) and g;
    iss_valid <= '1' when sel_valid = '1'
                      and op_t'pos(w(sel).ib.op) <= op_t'pos(OP_MEM)
                 else '0';
  end process;

  -- (5) Fetch arbiter: any warp whose buffer is empty or on the wrong path
  p_fetch : process(all)
  begin
    if_req_valid <= '0';
    if_req_wid   <= 0;
    if_req_pc    <= (others => '0');
    for i in wid_t loop        -- fixed priority for brevity
      if w(i).valid = '1' and w(i).if_busy = '0' and (or cur_mask(i)) = '1'
         and (w(i).ib_valid = '0' or w(i).ib_pc /= cur_pc(i)) then
        if_req_valid <= '1';
        if_req_wid   <= i;
        if_req_pc    <= cur_pc(i);
        exit;
      end if;
    end loop;
  end process;

  -- (6) BAR.SYNC status
  --     Reports whether every thread here has reached the barrier.
  p_bar : process(all)
    variable all_in, any_v : std_logic;
  begin
    all_in := '1';
    any_v  := '0';
    for i in wid_t loop
      if w(i).valid = '1' then
        any_v := '1';
        if (w(i).at_bar or w(i).exited) /= mask_t'(others => '1') then
          all_in := '0';
        end if;
      end if;
    end loop;
    resident    <= any_v;
    bar_arrived <= all_in;
  end process;

  -- (7) Architectural state update
  --     Updates the warp table: new PCs, stall counters, pending results,
  --     blocked/finished threads, newly launched warps.
  p_state : process(clk)
    variable v    : warp_arr_t;
    variable act  : mask_t;
    variable inst : inst_t;
  begin
    if rising_edge(clk) then
      if rst = '1' then
        for i in wid_t loop
          w(i).valid <= '0';
        end loop;
        last    <= 0;
        yielded <= '0';
      else
        v := w;

        for i in wid_t loop
          if v(i).stall > 0 then v(i).stall := v(i).stall - 1; end if;
        end loop;

        -- fetch handshake
        if if_req_valid = '1' then v(if_req_wid).if_busy := '1'; end if;
        if if_rsp_valid = '1' then
          v(if_rsp_wid).ib       := if_rsp_inst;
          v(if_rsp_wid).ib_pc    := if_rsp_pc;
          v(if_rsp_wid).ib_valid := '1';
          v(if_rsp_wid).if_busy  := '0';
        end if;

        -- issue side effects
        if sel_valid = '1' then
          inst := w(sel).ib;
          act  := cur_mask(sel);       -- lanes on this path
          last <= sel;
          yielded <= inst.ctrl.yield;
          v(sel).ib_valid := '0';
          v(sel).stall    := inst.ctrl.stall;

          if inst.ctrl.wr_bar < N_DEP then
            v(sel).dep(inst.ctrl.wr_bar) := v(sel).dep(inst.ctrl.wr_bar) + 1;
          end if;
          if inst.ctrl.rd_bar < N_DEP then
            v(sel).dep(inst.ctrl.rd_bar) := v(sel).dep(inst.ctrl.rd_bar) + 1;
          end if;

          for l in 0 to N_LANE-1 loop
            if act(l) = '1' then
              case inst.op is
                when OP_BRA =>         -- divergence is just differing PCs
                  if iss_mask(l) = '1' then v(sel).pc(l) := inst.target;
                  else v(sel).pc(l) := w(sel).pc(l) + 1;
                  end if;
                when OP_BSYNC =>       -- park; PC advances on release
                  v(sel).in_bsync(l) := '1';
                  v(sel).bsync_id(l) := inst.conv;
                when OP_BARSYNC =>
                  v(sel).at_bar(l) := '1';
                when OP_EXIT =>
                  if iss_mask(l) = '1' then v(sel).exited(l) := '1';
                  else v(sel).pc(l) := w(sel).pc(l) + 1;
                  end if;
                when others =>
                  v(sel).pc(l) := w(sel).pc(l) + 1;
              end case;
            end if;
          end loop;

          if inst.op = OP_BSSY then v(sel).conv(inst.conv) := act; end if;
        end if;

        -- dependency barrier releases
        if rd_rel_valid = '1' then
          v(rd_rel_wid).dep(rd_rel_bar) := v(rd_rel_wid).dep(rd_rel_bar) - 1;
        end if;
        if wr_rel_valid = '1' then
          v(wr_rel_wid).dep(wr_rel_bar) := v(wr_rel_wid).dep(wr_rel_bar) - 1;
        end if;

        -- predicate writeback
        if pw_valid = '1' then
          v(pw_wid).pred(pw_pred) :=
            (v(pw_wid).pred(pw_pred) and not pw_mask) or (pw_data and pw_mask);
        end if;

        for i in wid_t loop
          -- reconvergence: every live participant has arrived
          for b in 0 to N_CONV-1 loop
            act := (others => '0');
            for l in 0 to N_LANE-1 loop
              if v(i).in_bsync(l) = '1' and v(i).bsync_id(l) = b then
                act(l) := '1';
              end if;
            end loop;
            if (or act) = '1' and
               (v(i).conv(b) and not v(i).exited and not act)
                 = mask_t'(others => '0') then
              for l in 0 to N_LANE-1 loop
                if act(l) = '1' then
                  v(i).in_bsync(l) := '0';
                  v(i).pc(l)       := v(i).pc(l) + 1;
                end if;
              end loop;
            end if;
          end loop;

          if bar_release = '1' then
            for l in 0 to N_LANE-1 loop
              if v(i).at_bar(l) = '1' then
                v(i).at_bar(l) := '0';
                v(i).pc(l)     := v(i).pc(l) + 1;
              end if;
            end loop;
          end if;

          if v(i).exited = mask_t'(others => '1') then
            v(i).valid := '0';
          end if;
        end loop;

        -- launch (slot must be free)
        if launch_valid = '1' then
          v(launch_wid).valid    := '1';
          v(launch_wid).pc       := (others => launch_pc);
          v(launch_wid).exited   := not launch_mask;
          v(launch_wid).in_bsync := (others => '0');
          v(launch_wid).at_bar   := (others => '0');
          v(launch_wid).conv     := (others => (others => '0'));
          v(launch_wid).pred     := (others => (others => '0'));
          v(launch_wid).dep      := (others => 0);
          v(launch_wid).stall    := 0;
          v(launch_wid).ib_valid := '0';
          v(launch_wid).if_busy  := '0';
        end if;

        w <= v;
      end if;
    end if;
  end process;
end architecture;

---------------------------------------------------------------------------
-- SM top: 4 independent partitions. Hardware shared between them (L1/SMEM
-- crossbar, I-cache, TEX) sits behind the black-box ports. The only shared
-- control modelled is BAR.SYNC, assuming ONE resident thread block.
--
-- Datapath per partition (H100, behind iss_*):
--   RF      64 KB = 16384 x 32b = 512 warp-registers of 1024b, banked
--   FUs     32 FP32, 32 INT32, 16 FP64, 1 Tensor Core, LD/ST, SFU
-- SM-shared: 256 KB L1D / shared memory
---------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use work.sm_pkg.all;

entity streaming_multiprocessor is
  port (
    clk, rst     : in std_logic;
    launch_valid : in std_logic_vector(0 to N_PART-1);
    launch_wid   : in wid_t;
    launch_pc    : in pc_t;
    launch_mask  : in mask_t
  );
end entity;

architecture struct of streaming_multiprocessor is
  signal arrived, resident : std_logic_vector(0 to N_PART-1);
  signal bar_release       : std_logic;
begin
  bar_release <= (and arrived) and (or resident);

  g_part : for p in 0 to N_PART-1 generate
    -- black boxes attach to these (front end drives if_rsp_*, back end the rest)
    signal if_req_valid, if_rsp_valid, iss_valid : std_logic;
    signal rd_rel_valid, wr_rel_valid, pw_valid  : std_logic;
    signal if_req_wid, if_rsp_wid, iss_wid       : wid_t;
    signal rd_rel_wid, wr_rel_wid, pw_wid        : wid_t;
    signal if_req_pc, if_rsp_pc                  : pc_t;
    signal if_rsp_inst, iss_inst                 : inst_t;
    signal iss_mask, pw_mask, pw_data            : mask_t;
    signal fu_ready : std_logic_vector(op_t'pos(OP_MEM) downto 0);
    signal rd_rel_bar, wr_rel_bar : natural range 0 to N_DEP-1;
    signal pw_pred : natural range 0 to 6;
  begin
    u_part : entity work.sm_partition
      port map (
        clk => clk, rst => rst,
        launch_valid => launch_valid(p), launch_wid => launch_wid,
        launch_pc => launch_pc, launch_mask => launch_mask,
        if_req_valid => if_req_valid, if_req_wid => if_req_wid,
        if_req_pc => if_req_pc, if_rsp_valid => if_rsp_valid,
        if_rsp_wid => if_rsp_wid, if_rsp_pc => if_rsp_pc,
        if_rsp_inst => if_rsp_inst, fu_ready => fu_ready,
        iss_valid => iss_valid, iss_wid => iss_wid,
        iss_inst => iss_inst, iss_mask => iss_mask,
        rd_rel_valid => rd_rel_valid, rd_rel_wid => rd_rel_wid,
        rd_rel_bar => rd_rel_bar, wr_rel_valid => wr_rel_valid,
        wr_rel_wid => wr_rel_wid, wr_rel_bar => wr_rel_bar,
        pw_valid => pw_valid, pw_wid => pw_wid, pw_pred => pw_pred,
        pw_mask => pw_mask, pw_data => pw_data,
        bar_arrived => arrived(p), resident => resident(p),
        bar_release => bar_release);
  end generate;
end architecture;
