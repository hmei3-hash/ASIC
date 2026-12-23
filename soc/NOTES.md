# SoC 部分交接笔记

写给接手 `soc/` 的人。模块说明和结果表在 [README.md](README.md)，这里只记录 README 没有的内容：环境、决定的原因、数字的来历、没做的部分。数字截至 2026-12-23。

## 状态

- `kvt_top`（KV 单元）已接好并通过仿真：压缩单元 `kvm_top` + V 累加引擎 `kva_vsum`。
- 用到了 PR 3 里的 `kvm_reader` 修复（已合并）。没有它，`run_tile.sh` 的种子 4 会卡死，因为前 8 组全是 8 bit 时，第一拍要 66 字节，而旧缓冲收不下。
- 没有布局布线、FPGA、形式验证或门级仿真，仓库也没有 CI，测试要手动跑。

## 环境

| 工具 | 版本 | 来源 |
|---|---|---|
| Verilator | 5.020 | Ubuntu 软件包 `verilator` |
| Yosys | 0.33 | Ubuntu 软件包 `yosys` |
| Python / numpy | 3 / 2.5.3 | `pip install numpy` |
| sv2v | 0.0.13 | `https://github.com/zachjs/sv2v/releases/download/v0.0.13/sv2v-Linux.zip` |
| OpenSTA | 2.5.0 | 解开下面的 OpenROAD 包，用 `bin/sta` |
| Nangate 45 nm | typical | `https://raw.githubusercontent.com/The-OpenROAD-Project/OpenROAD-flow-scripts/master/flow/platforms/nangate45/lib/NangateOpenCellLibrary_typical.lib` |

OpenROAD 包：`https://conda.anaconda.org/litex-hub/linux-64/openroad-2.0_12381_g01bba3695-20240223_100318_py37.tar.bz2`。只需解包，不需要 conda。Nangate 文件的 sha256 以 `8d540a4d4cf6d09d` 开头。

## 怎么跑

在仓库根目录：

    python3 soc/model/soc_model.py                       # 性能模型，全部表格
    (cd soc/model && python3 -m unittest)                # 9 个测试
    soc/tb/run.sh                                        # kva，5.1 倍格式
    soc/tb/run_kvc.sh                                    # kva 接压缩单元的拆包器
    soc/tb/run_vsum.sh                                   # kva_vsum
    soc/tb/run_tile.sh                                   # kvt_top，6 个种子，四核约 5 到 10 分钟
    REAL="tables.npz ref.npz" OUT=/tmp/real soc/tb/run_tile.sh 3    # 用真实模型的 KV
    python3 soc/tb/faults.py vsum                        # 20 个注入错误，约 3 分钟
    python3 soc/tb/faults.py tile                        # 14 个注入错误，约半小时
    export LIB=nangate.lib SV2V=sv2v STA=sta             # 用绝对路径
    soc/syn/run.sh OUT_DIR                               # 面积、时序、能耗
    soc/syn/decode.sh OUT_DIR                            # 4.1 倍解压矩阵的一行，约 3 分钟
    LIB=$LIB python3 syn/kvm.py 8                        # 压缩单元各部分面积；4 是半速版

`faults.py` 复用 `run_vsum.sh` 和 `run_tile.sh` 在 `/tmp` 里留下的向量，要先跑它们。真实数据是两个小模型的 `*_tables.npz` 和 `*_ref.npz`，不在仓库里，在项目共享文件夹的 `kv-format-4p1/`。

## 关键决定和原因

1. **只做推理的逐词生成，不做训练。** 用户确认过。32K 词的提示至少要 12.5 秒才能读完，所以应与 GPU 搭配，由 GPU 读提示。
2. **KV 单元放在计算单元里，不放在内存旁边。** 在内存旁解压，片上网络要搬全部原始数据，会成为瓶颈。
3. **采用 4.1 倍格式，不用 5.1 倍。** 用户选定。5.1 倍（`kva`，K 和 V 都不解压）更省电更快，但阅读题在两个小模型上掉 5.8 和 6.7 分。`kva` 保留作论文对照。
4. **K 解压，V 直接累加。** 4.1 倍格式存 K 前去掉了 RoPE，每个词需要不同的 query 变换，所以 K 不能在码上算。V 没有旋转，四个 query 各累加完再做一次反变换即可。
5. **V 累加不用乘法器阵列。** 每个 query 先算好权重的 16 个倍数，各通道查两次表再相加。
6. **步长不进累加器。** 每个分量的步长是固定的，累加后由压缩单元乘一次。
7. **`headroom`。** 压缩单元的步长乘法是按单个块定的位宽。累加后任何分量都可能最大，不留余量会削顶：实测约 80% 的和受影响，误差 9% 到 14%。每张矩阵存 3 bit，放在标量表的 [122:120]。
8. **每个头单独存成一段。** 一条 V 命令只能累加同一张矩阵的块。
9. **全速解压（`G=8`），24 个单元。** 半速版只省 40% 逻辑，却少一半速度。24 个全速单元已能跟上一颗 HBM4。这是我们选的默认值，**用户还没有确认**。模型里 `SOC_HBM` 是 24 个单元，`SOC_HBM_32` 保留 32 个单元的结果。余量不大：每步 KV 单元要 24.5 ms，读内存要 25.5 ms；每个单元的网络口也要从每拍 64 字节加宽到 128 字节。
10. **CPU 用现成的 Cheshire/CVA6。** 自研力量放在 KV 单元。还没有开始集成。

## 接口约定

- **`vc_eref`**：不小于这一段所有块头指数的数。写入时从 `wh_exp` 取最大值，按段保存。太大会损失精度，太小会算错。
- **权重**：无符号 Q0.16，每块一个 64 bit 字，含四个 query。真实权重乘 2 的 `vc_wexp` 次方后再量化，让最大值接近 1。
- **权重和必须为 1**，因为 V 的均值只加一次。原始存储的词由外部加上“权重 ×（V − 均值）”。
- **`rd` 口**：解压的 K 和 V 的和会交错出现，用 `rd_sum` 区分；同一命令的四个和按 query 顺序输出。
- **写入**：`mw_last` 之后才能读，`wh_valid` 只表示已编码。
- **头维度**：64 维的头两个共用一个块，两个头的权重不同，要分两次累加再各取一半。测试只覆盖每块一组权重。

## 数字的来历

- **全速 2.02 拍、半速 4.03 拍**：`run_tile.sh` 的仿真，两个小模型的真实表格，每段 1,500 块，无停顿。
- **1,373 词/秒**：性能模型的上限。Llama-3.1-8B，权重 8 bit，32K 上下文，35 个并发请求装满 48 GB，内存有效带宽 85%，乘加器利用率 80%。不压缩是 333（8 个请求）。这不是仿真结果。
- **97 W**：每个 K 块 8.4 nJ × 每词 32 层 × 8 个 KV 头 × 32,768 个 K 块 × 1,373 词/秒。
  8.4 nJ = 每行每拍 32.7 pJ × 128 行 × 2 拍，来自 `decode.sh` 的门级翻转和 OpenSTA。
  条件是 Nangate 45 nm、高斯数据、布局前；不含连线、毛刺、时钟树和矩阵存储读取。
  只算解压矩阵，不是整颗芯片的功耗。先进工艺没有测。
- **1,480 万和 890 万门**：压缩单元在 sky130 的综合面积除以 NAND2 面积，不含两份 128 KB 矩阵存储。在 Nangate 45 nm 是 11.3 和 6.9 mm²，`kva_vsum` 是 0.55 mm²。
- **旧数字**：早期写过的 0.70/0.99 mm²、348/362 pJ 和 1.8 ns 已作废。当时综合没有给大扇出的线加缓冲。现行数字以 README 和 `run.sh` 输出为准，且只属于 5.1 倍格式。

## 没做的部分和接口设想

以下是设想，没有写成 RTL。

- **K 打分**：`rd` 每拍最多出一个 K 块（128 个 BF16），长期平均每 2 拍一个。四个 query 各做一次 128 维点积，即每 2 拍 512 次乘加。`syn/baseline/kvb_lanes.sv` 是共享指数的 BF16 阵列，可作起点。
- **softmax**：四个 query 各保存一段的分数，求最大值，算指数和总和，再输出 Q0.16 权重和 `vc_wexp`。权重要等整段 K 打完分才有，所以 V 应与下一个头的 K 并行，中间需要缓存：32K 词 × 8 字节 = 256 KB，两段交替则翻倍。这块面积没有算过。
- **`vc_wexp` 只有一个**，四个 query 共用。若各 query 的最大权重相差很大，小的那个会损失精度，可考虑改成每个 query 一个。
- **KV DMA**：产生地址和 AXI 突发、装载矩阵（每张 274 个 512 bit 字）、保存每段最后一个半满的字、保存 `eref`、旁路前 4 个原始词。
- **矩阵单元、片上网络、CPU 集成**：没有 RTL。

## 风险

- **功耗和面积集中在解压矩阵**，它占压缩单元逻辑的四分之三以上。
- **精度**：4.1 倍格式在 Llama-3.2-1B 的阅读题上掉 2.2 分（95% 区间 0.4 到 3.9）。大模型、长上下文和长推理没有测。
- **1 GHz 没有证明**：45 nm 布局前最慢路径，`kva_vsum` 1.3 ns，`kva` 2.2 ns；压缩单元在 130 nm 是 5.2 ns。

## 建议的下一步

1. ~~合并 PR 3 和 PR 4。~~ 已于 2026-12-23 合并。
2. 请用户确认 24 个全速单元这个默认值。
3. 降低解压矩阵的功耗。先用真实数据重测，再试更窄的系数或分量，每次改动都要重测正确率。
4. 写 K 打分和 softmax，在 RTL 里跑通一个头的完整注意力。
5. 写 KV DMA，再接 Cheshire。
6. 在更先进的开源工艺库上重做时序和功耗。

架构文档（需要项目权限）：https://claude.ai/artifact/BQz1wNR9ys2USfSzFbNHvL
