-- ===========================================================================
-- Conceptual GH100 (H100 SXM5) chip level. VHDL-2008. Compile after gpu_sm.vhd.
-- Interfaces + function only: leaf blocks are empty black boxes.
--
--  host <=PCIe=> [pcie_ctrl] -> [gsp] [gigathread] [copy_engine]
--                                          | launch      |
--                              8 x [gpc: 9 TPC x 2 SM]   |
--                                          |             |
--     [mmu_hub] ====================== [ crossbar ] ============ [nvlink] <=> GPUs
--                                          |
--                          12 x [L2 partition -> HBM3 ctrl] <=> HBM3
--
--  Die has 144 SMs / 12 memory controllers; SXM5 ships 132 / 10 (rest fused
--  off for yield). Which units are off differs per chip: masks are examples.
--  Omitted: NVDEC/NVJPG, graphics units, clocks, power, JTAG.
-- ===========================================================================
library ieee;
use ieee.std_logic_1164.all;
use work.sm_pkg.all;

package gpu_pkg is
  constant N_GPC        : positive := 8;
  constant TPC_PER_GPC  : positive := 9;
  constant SM_PER_GPC   : positive := 2 * TPC_PER_GPC;
  constant N_SM         : positive := N_GPC * SM_PER_GPC;   -- 144
  constant N_MEMPART    : positive := 12;   -- 5 MB L2 + 512b HBM3 each
  constant N_NVLINK     : positive := 18;

  -- crossbar initiator (who asks) and target (who answers) numbering
  constant INI_CE     : natural  := N_SM;
  constant INI_NVL    : natural  := N_SM + 1;
  constant INI_MMU    : natural  := N_SM + 2;
  constant N_INI      : positive := N_SM + 3;
  constant TGT_NVL    : natural  := N_MEMPART;       -- peer GPU memory
  constant TGT_HOST   : natural  := N_MEMPART + 1;   -- system memory
  constant N_TGT      : positive := N_MEMPART + 2;

  constant TPC_EN_SXM5 : std_logic_vector(0 to N_GPC*TPC_PER_GPC-1) :=
    (8 | 17 | 26 | 35 | 44 | 53 => '0', others => '1');     -- 66 of 72
  constant MEM_EN_SXM5 : std_logic_vector(0 to N_MEMPART-1) :=
    (10 | 11 => '0', others => '1');                        -- 10 of 12

  type mem_op_t is (MEM_READ, MEM_WRITE, MEM_ATOMIC);

  type mem_req_t is record
    valid : std_logic;
    op    : mem_op_t;
    addr  : std_logic_vector(46 downto 0);
    data  : std_logic_vector(255 downto 0);    -- one 32-byte sector
    tag   : std_logic_vector(15 downto 0);     -- matches reply to request
  end record;

  type mem_rsp_t is record
    valid : std_logic;
    data  : std_logic_vector(255 downto 0);
    tag   : std_logic_vector(15 downto 0);
  end record;

  type launch_t is record                      -- one warp into one SM
    part_valid : std_logic_vector(0 to N_PART-1);
    wid        : wid_t;
    pc         : pc_t;
    mask       : mask_t;
  end record;

  type mem_req_v is array (natural range <>) of mem_req_t;
  type mem_rsp_v is array (natural range <>) of mem_rsp_t;
  type launch_v  is array (natural range <>) of launch_t;
  type hbm_dq_v  is array (natural range <>) of std_logic_vector(511 downto 0);
  type hbm_ca_v  is array (natural range <>) of std_logic_vector(95 downto 0);
end package;

------------------------------------------------------------------ PCIe Gen5 x16
-- Link to the CPU. Host writes commands and registers (inbound); the GPU does
-- DMA to and from system memory (outbound).
library ieee; use ieee.std_logic_1164.all; use work.gpu_pkg.all;
entity pcie_ctrl is
  port (
    clk, rst           : in  std_logic;
    refclk, perst_n    : in  std_logic;
    rx_p, rx_n         : in  std_logic_vector(15 downto 0);
    tx_p, tx_n         : out std_logic_vector(15 downto 0);
    host_cmd           : out mem_req_t;   -- doorbells, register accesses
    host_cmd_rsp       : in  mem_rsp_t;
    sysmem_req         : in  mem_req_t;   -- GPU -> system memory
    sysmem_ready       : out std_logic;
    sysmem_rsp         : out mem_rsp_t;
    irq                : in  std_logic    -- sent to host as MSI-X
  );
end entity;
architecture blackbox of pcie_ctrl is begin end architecture;

------------------------------------------------------------ GSP (RISC-V core)
-- On-chip management processor running firmware: init, error handling,
-- much of what the kernel driver used to do on the CPU.
library ieee; use ieee.std_logic_1164.all; use work.gpu_pkg.all;
entity gsp is
  port (
    clk, rst     : in  std_logic;
    host_cmd     : in  mem_req_t;
    host_cmd_rsp : out mem_rsp_t;
    chan_cmd     : out mem_req_t;     -- work submissions, passed on
    fault        : in  std_logic;     -- e.g. page fault
    irq          : out std_logic
  );
end entity;
architecture blackbox of gsp is begin end architecture;

------------------------------------------------------------- GigaThread engine
-- Reads kernel launch descriptors, splits the grid into thread blocks, and
-- assigns each block's warps to an SM with enough free registers/slots.
library ieee; use ieee.std_logic_1164.all; use work.gpu_pkg.all;
entity gigathread is
  port (
    clk, rst   : in  std_logic;
    chan_cmd   : in  mem_req_t;
    sm_enabled : in  std_logic_vector(0 to N_SM-1);
    sm_free    : in  std_logic_vector(0 to N_SM-1);   -- can take a block
    launch     : out launch_v(0 to N_SM-1);
    copy_cmd   : out mem_req_t                        -- to copy engine
  );
end entity;
architecture blackbox of gigathread is begin end architecture;

------------------------------------------------------------------ Copy engine
-- DMA host <-> HBM <-> peer, concurrently with compute (cudaMemcpyAsync).
library ieee; use ieee.std_logic_1164.all; use work.gpu_pkg.all;
entity copy_engine is
  port (
    clk, rst  : in  std_logic;
    copy_cmd  : in  mem_req_t;
    mem_req   : out mem_req_t;
    mem_ready : in  std_logic;
    mem_rsp   : in  mem_rsp_t
  );
end entity;
architecture blackbox of copy_engine is begin end architecture;

------------------------------------------------------------------- SM wrapper
-- Scheduler from gpu_sm.vhd plus the memory side: L1D / shared memory
-- (256 KB), instruction cache, micro-TLB. Only misses leave the SM.
library ieee; use ieee.std_logic_1164.all;
use work.sm_pkg.all; use work.gpu_pkg.all;
entity sm_top is
  port (
    clk, rst, enable : in  std_logic;
    launch    : in  launch_t;
    free      : out std_logic;
    mem_req   : out mem_req_t;
    mem_ready : in  std_logic;
    mem_rsp   : in  mem_rsp_t
  );
end entity;
architecture struct of sm_top is
  signal part_launch : std_logic_vector(0 to N_PART-1);
  signal sm_rst      : std_logic;
begin
  sm_rst      <= rst or not enable;     -- fused-off SMs stay in reset
  part_launch <= launch.part_valid when enable = '1' else (others => '0');

  u_sched : entity work.streaming_multiprocessor
    port map (clk => clk, rst => sm_rst, launch_valid => part_launch,
              launch_wid => launch.wid, launch_pc => launch.pc,
              launch_mask => launch.mask);
  -- free, mem_req: driven by LD/ST + L1 logic (not modelled)
end architecture;

--------------------------------------------------------------------------- GPC
-- Graphics Processing Cluster: physical grouping of 9 TPCs (2 SMs each).
library ieee; use ieee.std_logic_1164.all; use work.gpu_pkg.all;
entity gpc is
  generic (TPC_EN : std_logic_vector(0 to TPC_PER_GPC-1));
  port (
    clk, rst  : in  std_logic;
    launch    : in  launch_v(0 to SM_PER_GPC-1);
    free      : out std_logic_vector(0 to SM_PER_GPC-1);
    mem_req   : out mem_req_v(0 to SM_PER_GPC-1);
    mem_ready : in  std_logic_vector(0 to SM_PER_GPC-1);
    mem_rsp   : in  mem_rsp_v(0 to SM_PER_GPC-1)
  );
end entity;
architecture struct of gpc is
begin
  g_sm : for s in 0 to SM_PER_GPC-1 generate
    u_sm : entity work.sm_top
      port map (clk => clk, rst => rst, enable => TPC_EN(s/2),
                launch => launch(s), free => free(s), mem_req => mem_req(s),
                mem_ready => mem_ready(s), mem_rsp => mem_rsp(s));
  end generate;
end architecture;

---------------------------------------------------------------------- Crossbar
-- On-chip network. Routes each request by address to a target (addresses are
-- hashed across memory partitions) and routes the reply back.
library ieee; use ieee.std_logic_1164.all; use work.gpu_pkg.all;
entity crossbar is
  port (
    clk, rst  : in  std_logic;
    mem_en    : in  std_logic_vector(0 to N_MEMPART-1);
    ini_req   : in  mem_req_v(0 to N_INI-1);
    ini_ready : out std_logic_vector(0 to N_INI-1);
    ini_rsp   : out mem_rsp_v(0 to N_INI-1);
    tgt_req   : out mem_req_v(0 to N_TGT-1);
    tgt_ready : in  std_logic_vector(0 to N_TGT-1);
    tgt_rsp   : in  mem_rsp_v(0 to N_TGT-1)
  );
end entity;
architecture blackbox of crossbar is begin end architecture;

------------------------------------------------- Memory partition: L2 + HBM3
-- L2: this partition's share of the GPU-wide cache; atomics execute here.
-- Controller: turns L2 misses/evictions into DRAM commands, handles
-- bank scheduling, refresh and ECC.
library ieee; use ieee.std_logic_1164.all; use work.gpu_pkg.all;
entity mem_partition is
  port (
    clk, rst, enable : in    std_logic;
    req       : in    mem_req_t;
    ready     : out   std_logic;
    rsp       : out   mem_rsp_t;
    hbm_ck    : out   std_logic;
    hbm_ca    : out   std_logic_vector(95 downto 0);   -- command/address
    hbm_dq    : inout std_logic_vector(511 downto 0)   -- data
  );
end entity;
architecture blackbox of mem_partition is begin end architecture;

----------------------------------------------------------------------- MMU hub
-- Virtual -> physical translation: serves TLB misses by walking page tables
-- in memory; raises a fault if a page is not resident (unified memory).
library ieee; use ieee.std_logic_1164.all; use work.gpu_pkg.all;
entity mmu_hub is
  port (
    clk, rst  : in  std_logic;
    walk_req  : out mem_req_t;
    walk_ready: in  std_logic;
    walk_rsp  : in  mem_rsp_t;
    fault     : out std_logic
  );  -- TLB invalidate/miss side channels omitted
end entity;
architecture blackbox of mmu_hub is begin end architecture;

------------------------------------------------------------------- NVLink 4.0
-- 18 links to other GPUs / NVSwitch; peers can read, write and do atomics
-- on each other's memory. 900 GB/s total, both directions.
library ieee; use ieee.std_logic_1164.all; use work.gpu_pkg.all;
entity nvlink is
  port (
    clk, rst   : in  std_logic;
    rx         : in  std_logic_vector(2*N_NVLINK-1 downto 0); -- diff pairs
    tx         : out std_logic_vector(2*N_NVLINK-1 downto 0); -- as 1 bit each
    out_req    : in  mem_req_t;    -- our access to a peer
    out_ready  : out std_logic;
    out_rsp    : out mem_rsp_t;
    in_req     : out mem_req_t;    -- a peer's access to us
    in_ready   : in  std_logic;
    in_rsp     : in  mem_rsp_t
  );
end entity;
architecture blackbox of nvlink is begin end architecture;

--------------------------------------------------------------------- GPU (top)
library ieee; use ieee.std_logic_1164.all; use work.gpu_pkg.all;
entity gpu is
  generic (
    TPC_EN : std_logic_vector(0 to N_GPC*TPC_PER_GPC-1) := TPC_EN_SXM5;
    MEM_EN : std_logic_vector(0 to N_MEMPART-1)         := MEM_EN_SXM5
  );
  port (
    clk, rst        : in    std_logic;
    pcie_refclk     : in    std_logic;
    pcie_perst_n    : in    std_logic;
    pcie_rx_p, pcie_rx_n : in  std_logic_vector(15 downto 0);
    pcie_tx_p, pcie_tx_n : out std_logic_vector(15 downto 0);
    nvlink_rx       : in    std_logic_vector(2*N_NVLINK-1 downto 0);
    nvlink_tx       : out   std_logic_vector(2*N_NVLINK-1 downto 0);
    hbm_ck          : out   std_logic_vector(0 to N_MEMPART-1);
    hbm_ca          : out   hbm_ca_v(0 to N_MEMPART-1);
    hbm_dq          : inout hbm_dq_v(0 to N_MEMPART-1)
  );
end entity;

architecture struct of gpu is
  signal host_cmd, chan_cmd, copy_cmd : mem_req_t;
  signal host_rsp           : mem_rsp_t;
  signal irq, fault         : std_logic;
  signal launch             : launch_v(0 to N_SM-1);
  signal sm_free, sm_en     : std_logic_vector(0 to N_SM-1);
  signal ini_req            : mem_req_v(0 to N_INI-1);
  signal ini_ready          : std_logic_vector(0 to N_INI-1);
  signal ini_rsp            : mem_rsp_v(0 to N_INI-1);
  signal tgt_req            : mem_req_v(0 to N_TGT-1);
  signal tgt_ready          : std_logic_vector(0 to N_TGT-1);
  signal tgt_rsp            : mem_rsp_v(0 to N_TGT-1);
begin
  g_en : for i in 0 to N_SM-1 generate
    sm_en(i) <= TPC_EN(i/2);
  end generate;

  -- Host side and control
  u_pcie : entity work.pcie_ctrl
    port map (clk => clk, rst => rst, refclk => pcie_refclk,
      perst_n => pcie_perst_n, rx_p => pcie_rx_p, rx_n => pcie_rx_n,
      tx_p => pcie_tx_p, tx_n => pcie_tx_n,
      host_cmd => host_cmd, host_cmd_rsp => host_rsp,
      sysmem_req => tgt_req(TGT_HOST), sysmem_ready => tgt_ready(TGT_HOST),
      sysmem_rsp => tgt_rsp(TGT_HOST), irq => irq);

  u_gsp : entity work.gsp
    port map (clk => clk, rst => rst, host_cmd => host_cmd,
      host_cmd_rsp => host_rsp, chan_cmd => chan_cmd,
      fault => fault, irq => irq);

  u_giga : entity work.gigathread
    port map (clk => clk, rst => rst, chan_cmd => chan_cmd,
      sm_enabled => sm_en, sm_free => sm_free,
      launch => launch, copy_cmd => copy_cmd);

  u_ce : entity work.copy_engine
    port map (clk => clk, rst => rst, copy_cmd => copy_cmd,
      mem_req => ini_req(INI_CE), mem_ready => ini_ready(INI_CE),
      mem_rsp => ini_rsp(INI_CE));

  -- Compute: 8 GPCs = 144 SMs
  g_gpc : for g in 0 to N_GPC-1 generate
    u_gpc : entity work.gpc
      generic map (TPC_EN => TPC_EN(g*TPC_PER_GPC to (g+1)*TPC_PER_GPC-1))
      port map (clk => clk, rst => rst,
        launch    => launch(g*SM_PER_GPC to (g+1)*SM_PER_GPC-1),
        free      => sm_free(g*SM_PER_GPC to (g+1)*SM_PER_GPC-1),
        mem_req   => ini_req(g*SM_PER_GPC to (g+1)*SM_PER_GPC-1),
        mem_ready => ini_ready(g*SM_PER_GPC to (g+1)*SM_PER_GPC-1),
        mem_rsp   => ini_rsp(g*SM_PER_GPC to (g+1)*SM_PER_GPC-1));
  end generate;

  -- Interconnect and translation
  u_xbar : entity work.crossbar
    port map (clk => clk, rst => rst, mem_en => MEM_EN,
      ini_req => ini_req, ini_ready => ini_ready, ini_rsp => ini_rsp,
      tgt_req => tgt_req, tgt_ready => tgt_ready, tgt_rsp => tgt_rsp);

  u_mmu : entity work.mmu_hub
    port map (clk => clk, rst => rst, walk_req => ini_req(INI_MMU),
      walk_ready => ini_ready(INI_MMU), walk_rsp => ini_rsp(INI_MMU),
      fault => fault);

  u_nvl : entity work.nvlink
    port map (clk => clk, rst => rst, rx => nvlink_rx, tx => nvlink_tx,
      out_req => tgt_req(TGT_NVL), out_ready => tgt_ready(TGT_NVL),
      out_rsp => tgt_rsp(TGT_NVL), in_req => ini_req(INI_NVL),
      in_ready => ini_ready(INI_NVL), in_rsp => ini_rsp(INI_NVL));

  -- Memory: L2 + HBM3
  g_mem : for m in 0 to N_MEMPART-1 generate
    u_mem : entity work.mem_partition
      port map (clk => clk, rst => rst, enable => MEM_EN(m),
        req => tgt_req(m), ready => tgt_ready(m), rsp => tgt_rsp(m),
        hbm_ck => hbm_ck(m), hbm_ca => hbm_ca(m), hbm_dq => hbm_dq(m));
  end generate;
end architecture;
