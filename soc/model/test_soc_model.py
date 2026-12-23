import unittest

from soc_model import (BLOCK_VALUES, INT8, KLT, KVC_33, KVC_33_DIRECT, KVC_42, KVC_44, LLAMA_8B, QWEN3_30B_A3B, RAW,
                       SOC_HBM, SOC_HBM_32, inverse_macs_per_cycle, kv_bytes_per_token, max_batch, step)


class SocModel(unittest.TestCase):
    def test_codec_sizes_match_the_block_format(self):
        """kvc stores a 16-bit header plus 128 codes per block."""
        size = {b: (16 + BLOCK_VALUES * b) / 8 for b in (2, 3, 4)}
        self.assertEqual((KVC_33.k_bytes, KVC_33.v_bytes), (size[3], size[3]))
        self.assertEqual((KVC_44.k_bytes, KVC_44.v_bytes), (size[4], size[4]))
        self.assertEqual((KVC_42.k_bytes, KVC_42.v_bytes), (size[4], size[2]))
        self.assertEqual(KVC_33.ratio, 5.12)
        self.assertEqual(KVC_42.ratio, 5.12)

    def test_kv_size_by_hand(self):
        # 32 layers x 8 KV heads x 128 values x (K and V) x 2 bytes
        self.assertEqual(kv_bytes_per_token(LLAMA_8B, RAW), 131072)
        self.assertEqual(kv_bytes_per_token(LLAMA_8B, KVC_33), 25600)

    def test_memory_time_by_hand(self):
        t, _ = step(SOC_HBM, LLAMA_8B, RAW, 32768, 8)
        kv = 131072 * 32768 * 8
        self.assertAlmostEqual(t["memory"], (kv + 7.5e9 + 131072 * 8) / (2048e9 * 0.85))

    def test_moe_reads_more_experts_as_the_batch_grows(self):
        one, many = QWEN3_30B_A3B.params_read(1), QWEN3_30B_A3B.params_read(1000)
        self.assertAlmostEqual(one, QWEN3_30B_A3B.params_per_token)
        self.assertAlmostEqual(many / (1.23e9 + 28.99e9), 1, places=6)

    def test_batch_fits_in_memory(self):
        for c in (RAW, INT8, KVC_33):
            b = max_batch(SOC_HBM, LLAMA_8B, c, 32768)
            used = 8.03e9 + kv_bytes_per_token(LLAMA_8B, c) * 32768 * b
            self.assertLessEqual(used, 48e9 * 0.95)

    def test_only_tile_side_decode_keeps_the_network_compressed(self):
        from dataclasses import replace
        near, _ = step(SOC_HBM, LLAMA_8B, KVC_33, 32768, 32)
        far, _ = step(SOC_HBM, LLAMA_8B, replace(KVC_33, in_tile=False), 32768, 32)
        self.assertEqual(near["memory"], far["memory"])
        self.assertGreater(far["network"], 4 * near["network"])

    def test_direct_attention_leaves_only_weights_to_the_matrix_unit(self):
        t, _ = step(SOC_HBM, LLAMA_8B, KVC_33_DIRECT, 32768, 32)
        self.assertAlmostEqual(t["matrix"], 32 * 7.5e9 / (SOC_HBM.tiles * SOC_HBM.macs * 1e9 * 0.8))

    def test_default_chip_keeps_the_rate_of_32_tiles(self):
        self.assertEqual(SOC_HBM.tflops, SOC_HBM_32.tflops)
        batch = max_batch(SOC_HBM, LLAMA_8B, KLT, 32768)
        for s in (SOC_HBM, SOC_HBM_32):
            t, _ = step(s, LLAMA_8B, KLT, 32768, batch)
            self.assertEqual(max(t, key=t.get), "memory")

    def test_klt_decompresses_k_only(self):
        self.assertAlmostEqual(KLT.ratio, 4.08, places=2)
        t, _ = step(SOC_HBM, LLAMA_8B, KLT, 32768, 32)
        k_blocks = 32 * 8 * 32768 * 32
        tile_cycles = SOC_HBM.tiles * 1e9
        self.assertAlmostEqual(t["kv unit"], 2 * k_blocks / tile_cycles)
        self.assertAlmostEqual(t["matrix"], (k_blocks * 128 * 4 + 32 * 7.5e9) / (tile_cycles * SOC_HBM.macs * 0.8))
        self.assertAlmostEqual(inverse_macs_per_cycle(SOC_HBM, LLAMA_8B, KLT, 32768, 32),
                               k_blocks * 128 * 128 / (max(t.values()) * tile_cycles))


if __name__ == "__main__":
    unittest.main()
