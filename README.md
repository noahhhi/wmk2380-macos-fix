# wmk2380-macos-fix

针对 **WMK2380**（23.8 寸 4K LG `LM238WR2-SPE1` / `LM238WR4` DCI-P3 广色域面板 + Realtek `RTD27xx` 公版驱动板 `demoset-1`）在 **Apple Silicon macOS** 下的原生 EDID、HDR10 与 ColorSync 白点校准补丁（**无需 BetterDisplay Pro**）。

## 解决的三个固件与 macOS 痛点

1. **公版 EDID 错报 `415 nits` 与 `sRGB` 基础色域**
   - 驱动板固件直接套用了 27 寸 HDR400 公版模板（序列号 `demoset-1`），CTA-861.3 `HDR Static Metadata` 峰值亮度码硬编码为 `CV = 98`（`0x62`），按公式 $50 \times 2^{98/32} \approx 417.71\text{ nits}$ 被 macOS / BetterDisplay 识别为 `415 nits`（EDR 余量被限制在 `4.18x`），且基础色度块错填为 sRGB。
   - 本仓库通过 `IOKit` 原生 `IOAVServiceSetVirtualEDIDMode` 向 Apple Silicon `DCPAVServiceProxy` 注入修正后的 256 字节 EDID：
     - 基础色域修正为 LG `LM238WR2-SPE1` 原生 DCI-P3 色度坐标；
     - CTA-861 色度块补齐 `DCI-P3` 标志位，HDR 峰值与最大帧平均亮度码修正为 `CV = 115`（`0x73` $\approx 603.7\text{ nits}$，BetterDisplay 识别为 **`600 nits`**，`maxPotentialEDR` 提升至 **`6.04x`**）；
     - 保留 `Vendor/Product/Week/Year/Size` 标识字节不变，确保 macOS 显示器 `UUID`、旋转角度与多屏排列不丢失。

2. **Realtek 驱动板息屏唤醒后 OSD RGB 白平衡（`49 / 47 / 49`）失效**
   - Realtek 公版固件在 DP 待机唤醒时不会重新把自定义 RGB 增益刷入硬件色彩乘法器，且 DDC `VCP 0x16/0x18/0x1A` 与物理 OSD 通道顺序错位。
   - 对齐 Realtek `RTD2014` SDK 的 12-bit `D-Domain CTS` 硬件乘法器映射（中心值 `50 ↔ 128`：`49 → 125/128 = 0.9765625`、`47 → 120/128 = 0.9375`），将白平衡修正直接写入 ICC 配置文件的 Apple 原生 48 字节 `vcgt` 公式标签：
     - 显示器物理菜单保持默认 `RGB = 50 / 50 / 50`，唤醒前后永远一致；
     - 由 Apple Silicon 10-bit 显示硬件管线持久加载 `vcgt`，且与 macOS `CoreBrightness` 原彩显示（True Tone / Harmony 线性 3×3 矩阵）互不覆盖。

3. **macOS SDR 与 HDR10 共用单个 ColorSync 配置文件槽位导致开 HDR 偏色**
   - macOS 对同一显示器仅维护单个 `CustomProfiles["1"]` 槽位。若开启 HDR10 时仍挂载 SDR 的 `P3 + Gamma 2.2 + vcgt` 配置，会与物理链路的 `BT.2020 + PQ` 管线冲突并扭曲 PQ 电光曲线。
   - `wmk2380-edid-ctl watch` 基于事件通知（`didChangeScreenParametersNotification` + `screensDidWakeNotification`，零轮询、0% 空闲 CPU）自动处理：
     - **默认零闪屏模式**：仅做 ColorSync 色彩配置同步（毫秒级切换 LUT，不触发 DP 重训练黑屏）；若需自动在重连后补刷虚拟 EDID（会触发一次虚拟 HPD 黑屏重握），可显式加 `--auto-edid` 或手动执行 `wmk2380-edid-ctl apply`；
     - **SDR 模式**（`maxPotentialEDR <= 1.05`）：自动绑定默认校准配置 `WMK2380_LGD_P3_D65_Gamma2.2_RGB49-47-49.icc`；
     - **HDR10 模式**（`maxPotentialEDR > 1.05`）：自动切回 macOS 原生 `BT.2020 + PQ` 工厂 HDR 配置，关闭 HDR 后自动切回 SDR 校准配置。

## 目录结构

- `src/wmk2380_ctl.swift`：原生 Swift 控制器与事件监听守护进程（仅依赖系统 `AppKit` / `ColorSync` / `CoreGraphics` / `IOKit`）
- `scripts/build_patches.py`：可复现生成修正版 EDID 与自定义 RGB 增益 `vcgt` ICC 配置（内置 `ColorSyncProfileVerify` 校验）
- `edid/wmk2380_factory_edid.bin`：原始 256 字节出厂 EDID 备份
- `edid/wmk2380_p3_600nits_bt2020.bin`：修正后的 `600 nits + LG DCI-P3` EDID
- `profiles/WMK2380_LGD_P3_Generic_D65_Gamma2.2.icc`：未修改的原版 LG P3 D65 Gamma 2.2 配置
- `profiles/WMK2380_LGD_P3_D65_Gamma2.2_RGB49-47-49.icc`：带 `RGB (49/47/49)` `vcgt` 硬件白点修正的默认 SDR 配置
- `install.sh` / `uninstall.sh`：一键编译、安装 LaunchAgent 与卸载还原脚本

## 安装与使用

1. 将显示器物理按键 OSD 菜单中的色温 RGB 增益恢复为默认的 **`50 / 50 / 50`**。
2. 运行安装脚本（默认生成并启用 `RGB 49 47 49`）：

```bash
./install.sh
```

如需自定义其他 OSD RGB 比例（例如 `50 48 49`）：

```bash
./install.sh --rgb 50 48 49
```

### 常用命令

```bash
# 查看当前虚拟 EDID、峰值亮度、SDR/HDR 模式与激活的 ColorSync 配置
"$HOME/Library/Application Support/WMK2380/wmk2380-edid-ctl" status

# 手动同步一次当前 SDR/HDR 对应的默认 ICC 配置
"$HOME/Library/Application Support/WMK2380/wmk2380-edid-ctl" sync-profile

# 临时恢复显示器出厂 415 nits EDID
"$HOME/Library/Application Support/WMK2380/wmk2380-edid-ctl" restore

# 完全卸载自启服务并恢复出厂 EDID
./uninstall.sh
```
