# 嵌入式 Linux 设备驱动开发面试完全指南 — Part 2c

# RK3588 音频 + 网卡控制器源码走读

---

## 目录

1. [RK3588 音频子系统概述](#1-rk3588-音频子系统概述)
2. [ASoC Codec Driver 源码走读](#2-asoc-codec-driver-源码走读)
3. [ASoC Platform Driver 源码走读](#3-asoc-platform-driver-源码走读)
4. [ASoC Machine Driver 源码走读](#4-asoc-machine-driver-源码走读)
5. [RK3588 GMAC 网卡驱动源码走读](#5-rk3588-gmac-网卡驱动源码走读)
6. [RK3588 USB3.0 / PCIe 控制器简介](#6-rk3588-usb30--pcie-控制器简介)

---

## 1. RK3588 音频子系统概述

### 1.1 RK3588 音频接口全景

RK3588 集成了丰富的音频接口，满足从语音采集到高清音频输出的全链路需求：

| 接口 | 数量 | 功能说明 | 典型应用场景 |
|------|------|----------|-------------|
| **I2S** | 8 通道（I2S0~I2S7，部分复用） | 标准音频串行接口，支持主/从模式 | 连接外部 Codec（如 RK809）、SPDIF 收发器 |
| **PDM** | 2 通道（PDM0~PDM1） | 脉冲密度调制接口 | 数字麦克风阵列（DMIC）输入 |
| **SPDIF** | 1 通道 | 索尼/飞利浦数字音频接口 | 光纤/同轴音频输出 |
| **DMIC** | 支持 | 直接数字麦克风接口 | 语音助手、远场拾音 |
| **HDMI Audio** | 集成 | 通过 HDMI 传输音频 | 电视/显示器音频输出 |
| **DP Audio** | 集成 | DisplayPort 音频 | 高端显示器音频 |
| **PCM** | 支持 | 脉冲编码调制 | 蓝牙语音、VoIP |

**RK3588 音频架构图**（逻辑视图）：

```
┌─────────────────────────────────────────────────────────────┐
│                        应用层 (ALSA Lib / tinyalsa)          │
├─────────────────────────────────────────────────────────────┤
│                      ALSA Core (sound/core/)                  │
│  ┌─────────────┐  ┌─────────────┐  ┌─────────────────────┐   │
│  │ PCM Core    │  │ Control     │  │ DAPM (Dynamic Audio │   │
│  │ (pcm.c)     │  │ (control.c) │  │ Power Management)   │   │
│  └─────────────┘  └─────────────┘  └─────────────────────┘   │
├─────────────────────────────────────────────────────────────┤
│                    ASoC Core (sound/soc/)                     │
│  ┌─────────────┐  ┌─────────────┐  ┌─────────────────────┐   │
│  │ soc-core.c  │  │ soc-pcm.c   │  │ soc-dapm.c          │   │
│  │ soc-dai.c   │  │ soc-component.c │ soc-compress.c    │   │
│  └─────────────┘  └─────────────┘  └─────────────────────┘   │
├─────────────────────────────────────────────────────────────┤
│                  ASoC 驱动层                                │
│  ┌─────────────┐  ┌─────────────┐  ┌─────────────────────┐   │
│  │ Codec Driver│  │ Platform    │  │ Machine Driver      │   │
│  │ (rk817_codec│  │ Driver      │  │ (rockchip_rk809.c)  │   │
│  │  /rt5640.c) │  │ (rockchip_  │  │                     │   │
│  │             │  │  i2s.c)     │  │                     │   │
│  └─────────────┘  └─────────────┘  └─────────────────────┘   │
├─────────────────────────────────────────────────────────────┤
│                  硬件层                                      │
│  ┌─────────────┐  ┌─────────────┐  ┌─────────────────────┐   │
│  │ RK809 Codec │  │ RK3588 I2S  │  │ HDMI/DP 音频        │   │
│  │ (I2C/SPI)   │  │ Controller  │  │ Controller          │   │
│  └─────────────┘  └─────────────┘  └─────────────────────┘   │
└─────────────────────────────────────────────────────────────┘
```

### 1.2 ASoC 架构三件套

ASoC（ALSA System on Chip）是嵌入式 Linux 音频的核心框架，将音频驱动拆分为三个独立组件：

#### 1.2.1 Codec Driver（编解码器驱动）

**职责**：控制音频编解码芯片（如 RK809、RT5640、ES8316）
- 芯片初始化与电源管理
- 音频路径切换（ADC/DAC/HP/SPK/MIC）
- 音量控制、静音控制
- DAPM widget 和 route 定义

**核心结构体**：`struct snd_soc_component_driver`、`struct snd_soc_dai_driver`

**典型文件**：`sound/soc/codecs/rk817_codec.c`、`sound/soc/codecs/rt5640.c`

#### 1.2.2 Platform Driver（平台控制器驱动）

**职责**：控制 SoC 内部的音频接口控制器（如 I2S、PDM、SPDIF）
- 配置 I2S/PDM 时钟（MCLK、BCLK、LRCLK）
- 配置数据格式（采样位宽、通道数）
- 管理 DMA 传输（音频数据流）
- 触发音频流（start/stop/pause）

**核心结构体**：`struct snd_soc_platform_driver`、`struct snd_pcm_ops`

**典型文件**：`sound/soc/rockchip/rockchip_i2s.c`、`sound/soc/rockchip/rockchip_pdm.c`

#### 1.2.3 Machine Driver（机器/板级驱动）

**职责**：将 Codec + Platform 组合成完整的音频链路
- 定义 DAI（Digital Audio Interface）链路连接关系
- 配置 DAI 格式（主从模式、时钟极性、数据格式）
- 解析设备树音频节点
- 注册声卡（snd_soc_card）

**核心结构体**：`struct snd_soc_card`、`struct snd_soc_dai_link`

**典型文件**：`sound/soc/rockchip/rockchip_rk809.c`、`sound/soc/rockchip/rockchip_rt5640.c`

### 1.3 RK3588 典型音频链路

以正点原子 ATK-RK3588 开发板为例，典型音频链路配置：

```
音频播放链路（Playback）：
┌──────────┐    I2S0    ┌──────────┐    Analog    ┌──────────┐
│  CPU DAI │ ─────────→ │ RK809    │ ──────────→ │ 耳机/喇叭 │
│(RK3588)  │   MCLK/BCLK│ Codec DAI│   HP/SPK   │          │
│  I2S0    │   LRCLK    │ I2S      │            │          │
└──────────┘            └──────────┘            └──────────┘

音频录制链路（Capture）：
┌──────────┐    Analog    ┌──────────┐    I2S0    ┌──────────┐
│ 麦克风   │ ───────────→ │ RK809    │ ─────────→ │  CPU DAI │
│(MIC_IN)  │   MIC        │ Codec DAI│   MCLK/BCLK│(RK3588)  │
│          │              │ I2S      │   LRCLK    │  I2S0    │
└──────────┘              └──────────┘            └──────────┘

HDMI 音频链路：
┌──────────┐    HDMI    ┌──────────┐
│ RK3588   │ ────────→ │ 电视/显示器│
│ HDMI TX  │   Audio  │          │
└──────────┘            └──────────┘
```

**RK3588 音频设备树节点概览**：

```dts
// arch/arm64/boot/dts/rockchip/rk3588.dtsi
i2s0: i2s@fe4a0000 {
    compatible = "rockchip,rk3588-i2s", "rockchip,rk3066-i2s";
    reg = <0x0 0xfe4a0000 0x0 0x1000>;
    interrupts = <GIC_SPI 160 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru MCLK_I2S0_8CH>, <&cru HCLK_I2S0_8CH>;
    clock-names = "mclk", "hclk";
    dmas = <&dmac0 2>;
    dma-names = "tx", "rx";
    status = "disabled";
};

i2s1: i2s@fe4a8000 { /* I2S1 */ };
i2s2: i2s@fe4b0000 { /* I2S2 */ };
i2s3: i2s@fe4b8000 { /* I2S3 */ };

pdm0: pdm@fe4c0000 {
    compatible = "rockchip,rk3588-pdm", "rockchip,pdm";
    reg = <0x0 0xfe4c0000 0x0 0x1000>;
    interrupts = <GIC_SPI 168 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru MCLK_PDM0>, <&cru HCLK_PDM0>;
    dmas = <&dmac0 6>;
    dma-names = "rx";
    status = "disabled";
};
```

---

## 2. ASoC Codec Driver 源码走读

### 2.1 RK809 Codec 驱动框架

**驱动文件**：`sound/soc/codecs/rk817_codec.c`（RK809 与 RK817 共用同一套 Codec 驱动）

RK809 是 Rockchip 为 RK3588 配套设计的 PMIC + Codec  combo 芯片，集成：
- 5 通道高效率 Buck DC-DC
- 9 通道 LDO
- 1 通道音频 Codec（24-bit DAC + ADC）
- 耳机功放（HP Driver）
- 麦克风偏置（MIC Bias）

#### 2.1.1 核心结构体定义

```c
// sound/soc/codecs/rk817_codec.c

struct rk817_codec_priv {
    struct snd_soc_component *component;
    struct rk808 *rk808;           // RK808/RK809 PMIC 核心结构体
    struct regmap *regmap;         // 寄存器映射
    struct clk *mclk;              // MCLK 时钟
    struct clk *pclk;              // PCLK 时钟
    
    // 音频路径状态
    int playback_path;             // 播放路径：HP / SPK / HP+SPK
    int capture_path;              // 录制路径：MIC / LINEIN
    
    // 音量缓存
    int hp_volume;                 // 耳机音量
    int spk_volume;                // 喇叭音量
    int mic_volume;                // 麦克风音量
    
    // 电源管理
    bool hp_mute;                  // 耳机静音状态
    bool spk_mute;                 // 喇叭静音状态
    
    // 工作模式
    int chip_ver;                  // 芯片版本
    struct gpio_desc *spk_ctl_gpio; // 喇叭控制 GPIO（外接功放使能）
    struct gpio_desc *hp_ctl_gpio;  // 耳机检测 GPIO
};

// DAI（Digital Audio Interface）私有数据
struct rk817_codec_dai_priv {
    struct rk817_codec_priv *rk817;
    unsigned int rate;             // 采样率
    unsigned int fmt;                // 数据格式
    unsigned int mclk_fs;            // MCLK 与采样率比值
};
```

#### 2.1.2 snd_soc_component_driver 注册

```c
// sound/soc/codecs/rk817_codec.c

static const struct snd_soc_component_driver soc_component_dev_rk817 = {
    .probe = rk817_codec_probe,           // 组件探测
    .remove = rk817_codec_remove,         // 组件移除
    .suspend = rk817_codec_suspend,       // 系统挂起
    .resume = rk817_codec_resume,         // 系统恢复
    
    // 控件（Controls）
    .controls = rk817_codec_controls,     // 音量、静音等控件数组
    .num_controls = ARRAY_SIZE(rk817_codec_controls),
    
    // DAPM Widgets
    .dapm_widgets = rk817_dapm_widgets,   // DAPM 组件
    .num_dapm_widgets = ARRAY_SIZE(rk817_dapm_widgets),
    
    // DAPM Routes
    .dapm_routes = rk817_dapm_routes,     // 音频通路路由
    .num_dapm_routes = ARRAY_SIZE(rk817_dapm_routes),
    
    // 端点定义
    .dapm_widgets_endpoints = true,
};

// DAI Driver 注册
static struct snd_soc_dai_driver rk817_dai[] = {
    {
        .name = "rk817-hifi",
        .id = RK817_HIFI,
        .playback = {
            .stream_name = "Playback",
            .channels_min = 1,
            .channels_max = 2,
            .rates = SNDRV_PCM_RATE_8000_192000,  // 支持 8k~192k
            .formats = (SNDRV_PCM_FMTBIT_S16_LE |
                       SNDRV_PCM_FMTBIT_S20_3LE |
                       SNDRV_PCM_FMTBIT_S24_LE |
                       SNDRV_PCM_FMTBIT_S32_LE),
        },
        .capture = {
            .stream_name = "Capture",
            .channels_min = 1,
            .channels_max = 2,
            .rates = SNDRV_PCM_RATE_8000_192000,
            .formats = (SNDRV_PCM_FMTBIT_S16_LE |
                       SNDRV_PCM_FMTBIT_S20_3LE |
                       SNDRV_PCM_FMTBIT_S24_LE |
                       SNDRV_PCM_FMTBIT_S32_LE),
        },
        .ops = &rk817_dai_ops,              // DAI 操作函数集
        .symmetric_rate = 1,                 // 播放/录制同采样率
        .symmetric_channels = 1,
        .symmetric_sample_bits = 1,
    },
};
```

#### 2.1.3 DAPM Widget 与 Route 定义

```c
// sound/soc/codecs/rk817_codec.c

// DAPM Widgets 定义音频路径上的节点
static const struct snd_soc_dapm_widget rk817_dapm_widgets[] = {
    // 输入端点
    SND_SOC_DAPM_INPUT("MIC"),
    SND_SOC_DAPM_INPUT("HPMIC"),
    
    // 输出端点
    SND_SOC_DAPM_OUTPUT("HPOL"),   // Headphone Out Left
    SND_SOC_DAPM_OUTPUT("HPOR"),   // Headphone Out Right
    SND_SOC_DAPM_OUTPUT("SPK"),    // Speaker
    
    // 麦克风偏置电源
    SND_SOC_DAPM_SUPPLY("MICBIAS", RK817_CODEC_DMICBIAS_CTL,
                        RK817_MICBIAS_VOL_SHIFT, 0, NULL, 0),
    
    // 输入混音器
    SND_SOC_DAPM_MIXER("Input Mixer", RK817_CODEC_ADC_CTL,
                       RK817_ADC_MUTE_SHIFT, 1,
                       rk817_input_mixer_controls,
                       ARRAY_SIZE(rk817_input_mixer_controls)),
    
    // ADC（模数转换）
    SND_SOC_DAPM_ADC("ADC", NULL, RK817_CODEC_ADC_CTL,
                     RK817_ADC_MUTE_SHIFT, 1),
    
    // DAC（数模转换）
    SND_SOC_DAPM_DAC("DAC", NULL, RK817_CODEC_DAC_CTL,
                     RK817_DAC_MUTE_SHIFT, 1),
    
    // 输出混音器
    SND_SOC_DAPM_MIXER("Output Mixer", SND_SOC_NOPM, 0, 0,
                       rk817_output_mixer_controls,
                       ARRAY_SIZE(rk817_output_mixer_controls)),
    
    // 耳机输出开关
    SND_SOC_DAPM_SWITCH("HP", SND_SOC_NOPM, 0, 0,
                        &rk817_hp_switch),
    
    // 喇叭输出开关
    SND_SOC_DAPM_SWITCH("SPK", SND_SOC_NOPM, 0, 0,
                        &rk817_spk_switch),
    
    // 时钟供应
    SND_SOC_DAPM_SUPPLY("MCLK", SND_SOC_NOPM, 0, 0,
                        NULL, 0),
};

// DAPM Routes 定义音频通路的连接关系
static const struct snd_soc_dapm_route rk817_dapm_routes[] = {
    // 录制路径：MIC → Input Mixer → ADC
    {"Input Mixer", "MIC Switch", "MIC"},
    {"Input Mixer", "HPMIC Switch", "HPMIC"},
    {"ADC", NULL, "Input Mixer"},
    {"ADC", NULL, "MICBIAS"},        // ADC 依赖 MICBIAS 电源
    
    // 播放路径：DAC → Output Mixer → HP/SPK
    {"Output Mixer", "DAC Switch", "DAC"},
    {"HP", "Switch", "Output Mixer"},
    {"SPK", "Switch", "Output Mixer"},
    {"HPOL", NULL, "HP"},
    {"HPOR", NULL, "HP"},
    {"SPK", NULL, "SPK"},
    
    // 时钟依赖
    {"DAC", NULL, "MCLK"},
    {"ADC", NULL, "MCLK"},
};
```

### 2.2 Codec 控件注册

```c
// sound/soc/codecs/rk817_codec.c

// 音量控件定义
static const struct snd_kcontrol_new rk817_codec_controls[] = {
    // 耳机音量
    SOC_DOUBLE_R_TLV("Headphone Volume",
                     RK817_CODEC_HPOUTL_CTL, RK817_CODEC_HPOUTR_CTL,
                     RK817_HPOUT_VOL_SHIFT, RK817_HPOUT_VOL_MASK,
                     0, hp_out_vol_tlv),
    
    // 喇叭音量
    SOC_SINGLE_TLV("Speaker Volume",
                   RK817_CODEC_SPKOUT_CTL, RK817_SPKOUT_VOL_SHIFT,
                   RK817_SPKOUT_VOL_MASK, 0, spk_out_vol_tlv),
    
    // 麦克风增益
    SOC_SINGLE_TLV("Mic Volume",
                   RK817_CODEC_MIC_CTL, RK817_MIC_VOL_SHIFT,
                   RK817_MIC_VOL_MASK, 0, mic_vol_tlv),
    
    // 静音控件
    SOC_DOUBLE_R("Headphone Switch",
                 RK817_CODEC_HPOUTL_CTL, RK817_CODEC_HPOUTR_CTL,
                 RK817_HPOUT_MUTE_SHIFT, 1, 1),
    SOC_SINGLE("Speaker Switch",
               RK817_CODEC_SPKOUT_CTL, RK817_SPKOUT_MUTE_SHIFT, 1, 1),
    
    // 音频路径选择
    SOC_ENUM_EXT("Playback Path", rk817_playback_path_enum,
                 rk817_playback_path_get, rk817_playback_path_put),
    SOC_ENUM_EXT("Capture Path", rk817_capture_path_enum,
                 rk817_capture_path_get, rk817_capture_path_put),
};

// 音量曲线（dB 映射）
static const DECLARE_TLV_DB_SCALE(hp_out_vol_tlv, -3900, 150, 0);
// 含义：最小 -39dB，步进 1.5dB，共 32 级 → -39dB ~ +7.5dB

static const DECLARE_TLV_DB_SCALE(spk_out_vol_tlv, -4800, 150, 0);
// 含义：最小 -48dB，步进 1.5dB

static const DECLARE_TLV_DB_SCALE(mic_vol_tlv, -1800, 150, 0);
// 含义：最小 -18dB，步进 1.5dB
```

### 2.3 DAI 操作函数集

```c
// sound/soc/codecs/rk817_codec.c

static const struct snd_soc_dai_ops rk817_dai_ops = {
    .hw_params = rk817_hw_params,       // 配置采样率、位宽、通道数
    .set_fmt = rk817_set_dai_fmt,       // 配置 I2S 格式
    .set_sysclk = rk817_set_sysclk,     // 配置系统时钟
    .startup = rk817_startup,           // 流启动
    .shutdown = rk817_shutdown,         // 流关闭
    .digital_mute = rk817_digital_mute, // 数字静音
};

// hw_params：根据采样率/位宽配置 Codec 寄存器
static int rk817_hw_params(struct snd_pcm_substream *substream,
                           struct snd_pcm_hw_params *params,
                           struct snd_soc_dai *dai)
{
    struct rk817_codec_priv *rk817 = snd_soc_component_get_drvdata(dai->component);
    unsigned int rate = params_rate(params);       // 获取采样率
    unsigned int width = params_width(params);     // 获取采样位宽
    unsigned int channels = params_channels(params); // 获取通道数
    unsigned int val = 0;
    
    dev_dbg(rk817->component->dev, "rate=%u, width=%u, channels=%u\n",
            rate, width, channels);
    
    // 配置采样率
    switch (rate) {
    case 8000:  val |= RK817_SAMPLE_RATE_8000;  break;
    case 11025: val |= RK817_SAMPLE_RATE_11025; break;
    case 16000: val |= RK817_SAMPLE_RATE_16000; break;
    case 22050: val |= RK817_SAMPLE_RATE_22050; break;
    case 32000: val |= RK817_SAMPLE_RATE_32000; break;
    case 44100: val |= RK817_SAMPLE_RATE_44100; break;
    case 48000: val |= RK817_SAMPLE_RATE_48000; break;
    case 88200: val |= RK817_SAMPLE_RATE_88200; break;
    case 96000: val |= RK817_SAMPLE_RATE_96000; break;
    case 176400: val |= RK817_SAMPLE_RATE_176400; break;
    case 192000: val |= RK817_SAMPLE_RATE_192000; break;
    default:
        dev_err(rk817->component->dev, "unsupported rate: %u\n", rate);
        return -EINVAL;
    }
    
    // 配置采样位宽
    switch (width) {
    case 16: val |= RK817_SAMPLE_WIDTH_16; break;
    case 20: val |= RK817_SAMPLE_WIDTH_20; break;
    case 24: val |= RK817_SAMPLE_WIDTH_24; break;
    case 32: val |= RK817_SAMPLE_WIDTH_32; break;
    default:
        dev_err(rk817->component->dev, "unsupported width: %u\n", width);
        return -EINVAL;
    }
    
    // 写入 Codec 寄存器
    regmap_update_bits(rk817->regmap, RK817_CODEC_SAMPLE_RATE,
                       RK817_SAMPLE_RATE_MASK | RK817_SAMPLE_WIDTH_MASK, val);
    
    return 0;
}

// set_fmt：配置 I2S 数据格式
static int rk817_set_dai_fmt(struct snd_soc_dai *dai, unsigned int fmt)
{
    struct rk817_codec_priv *rk817 = snd_soc_component_get_drvdata(dai->component);
    unsigned int val = 0;
    
    // 主从模式
    switch (fmt & SND_SOC_DAIFMT_MASTER_MASK) {
    case SND_SOC_DAIFMT_CBM_CFM:    // Codec 作为 Master
        val |= RK817_I2S_MODE_MASTER;
        break;
    case SND_SOC_DAIFMT_CBS_CFS:    // Codec 作为 Slave
        val |= RK817_I2S_MODE_SLAVE;
        break;
    default:
        return -EINVAL;
    }
    
    // I2S 格式（I2S / Left-justified / Right-justified / DSP）
    switch (fmt & SND_SOC_DAIFMT_FORMAT_MASK) {
    case SND_SOC_DAIFMT_I2S:
        val |= RK817_I2S_FMT_I2S;
        break;
    case SND_SOC_DAIFMT_LEFT_J:
        val |= RK817_I2S_FMT_LEFT_J;
        break;
    case SND_SOC_DAIFMT_RIGHT_J:
        val |= RK817_I2S_FMT_RIGHT_J;
        break;
    case SND_SOC_DAIFMT_DSP_A:
        val |= RK817_I2S_FMT_DSP;
        break;
    default:
        return -EINVAL;
    }
    
    // 时钟极性
    switch (fmt & SND_SOC_DAIFMT_INV_MASK) {
    case SND_SOC_DAIFMT_NB_NF:      // Normal BCLK + Normal Frame
        break;
    case SND_SOC_DAIFMT_IB_NF:      // Invert BCLK
        val |= RK817_I2S_BCLK_INV;
        break;
    case SND_SOC_DAIFMT_NB_IF:      // Invert Frame
        val |= RK817_I2S_LRCLK_INV;
        break;
    case SND_SOC_DAIFMT_IB_IF:      // Invert Both
        val |= RK817_I2S_BCLK_INV | RK817_I2S_LRCLK_INV;
        break;
    default:
        return -EINVAL;
    }
    
    regmap_update_bits(rk817->regmap, RK817_CODEC_I2S_CTL,
                       RK817_I2S_MODE_MASK | RK817_I2S_FMT_MASK |
                       RK817_I2S_BCLK_INV | RK817_I2S_LRCLK_INV, val);
    
    return 0;
}
```

### 2.4 调用链分析

```
Codec Driver 初始化调用链：

rk817_platform_probe()                    // 平台驱动入口
    └── rk817_codec_probe()               // snd_soc_component_driver.probe
            ├── snd_soc_component_init_regmap()
            │       └── 初始化 regmap
            ├── snd_soc_add_component_controls()
            │       └── 注册音量/静音控件到 ALSA
            ├── snd_soc_dapm_new_controls()
            │       └── 创建 DAPM widgets
            ├── snd_soc_dapm_add_routes()
            │       └── 建立 widget 间路由
            └── snd_soc_dapm_new_widgets()
                    └── 实例化 widget 电源状态

音频流配置调用链：

snd_pcm_hw_params()                         // ALSA PCM API
    └── soc_pcm_hw_params()               // ASoC 层
            ├── rk817_hw_params()         // Codec DAI ops
            │       └── 配置采样率/位宽寄存器
            └── rockchip_i2s_hw_params()  // Platform DAI ops
                    └── 配置 I2S 时钟/格式
```

---

## 3. ASoC Platform Driver 源码走读

### 3.1 RK3588 I2S 控制器驱动

**驱动文件**：`sound/soc/rockchip/rockchip_i2s.c`

RK3588 I2S 控制器特性：
- 支持 8 通道 I2S（I2S0~I2S7，部分复用为 SPDIF/PCM）
- 支持 Master/Slave 模式
- 支持多种数据格式：I2S、Left-justified、Right-justified、DSP
- 支持 8k~192k 采样率，16/20/24/32 bit
- 内置 DMA 接口，支持突发传输

#### 3.1.1 核心结构体定义

```c
// sound/soc/rockchip/rockchip_i2s.h

struct rk_i2s_dev {
    struct device *dev;
    struct snd_soc_dai_driver dai;
    struct clk *mclk;                // MCLK 时钟（Codec 主时钟）
    struct clk *hclk;                // HCLK 时钟（总线时钟）
    struct clk *bclk;                // BCLK 时钟（位时钟）
    struct clk *bclk_div;            // BCLK 分频器
    void __iomem *regs;              // I2S 寄存器基地址
    
    // DMA 相关
    struct snd_dmaengine_dai_dma_data capture_dma_data;
    struct snd_dmaengine_dai_dma_data playback_dma_data;
    
    // 配置参数
    unsigned int fmt;                // I2S 格式
    unsigned int mclk_freq;          // MCLK 频率
    unsigned int bclk_freq;          // BCLK 频率
    unsigned int lrck_freq;          // LRCK（采样时钟）频率
    int tx_ch;                       // 发送通道数
    int rx_ch;                       // 接收通道数
    int clk_trg;                     // 时钟触发源
    
    // 资源管理
    struct reset_control *reset;     // 复位控制器
    struct regmap *regmap;           // 寄存器映射
    
    // 兼容性
    const struct rk_i2s_pins *pins;  // 引脚配置
    const struct rk_i2s_soc_data *soc_data; // SoC 特定数据
};

// RK3588 I2S 寄存器定义（部分）
#define I2S_TXCR        0x0000      // 发送控制寄存器
#define I2S_RXCR        0x0004      // 接收控制寄存器
#define I2S_CKR         0x0008      // 时钟控制寄存器
#define I2S_TXFIFOLR    0x000C      // TX FIFO 水位
#define I2S_DMACR       0x0010      // DMA 控制寄存器
#define I2S_INTCR       0x0014      // 中断控制寄存器
#define I2S_INTSR       0x0018      // 中断状态寄存器
#define I2S_XFER        0x001C      // 传输控制寄存器
#define I2S_CLR         0x0020      // 清除寄存器
#define I2S_TXDR        0x0024      // TX FIFO 数据寄存器
#define I2S_RXDR        0x0028      // RX FIFO 数据寄存器
#define I2S_RXFIFOLR    0x002C      // RX FIFO 水位
#define I2S_TXCR_2CH    0x0030      // 2 通道发送控制
#define I2S_RXCR_2CH    0x0034      // 2 通道接收控制
#define I2S_CLKDIV      0x0038      // 时钟分频寄存器
```

#### 3.1.2 snd_soc_platform_driver 注册

```c
// sound/soc/rockchip/rockchip_i2s.c

static const struct snd_soc_component_driver rk_i2s_component = {
    .name = "rockchip-i2s",
};

static struct snd_soc_dai_driver rk_i2s_dai = {
    .probe = rk_i2s_dai_probe,
    .remove = rk_i2s_dai_remove,
    .ops = &rk_i2s_dai_ops,          // DAI 操作函数集
    .symmetric_rates = 1,            // 播放/录制同采样率
    .symmetric_sample_bits = 1,
    .playback = {
        .stream_name = "Playback",
        .channels_min = 2,
        .channels_max = 8,           // 最多 8 通道
        .rates = SNDRV_PCM_RATE_8000_192000,
        .formats = (SNDRV_PCM_FMTBIT_S8 |
                    SNDRV_PCM_FMTBIT_S16_LE |
                    SNDRV_PCM_FMTBIT_S20_3LE |
                    SNDRV_PCM_FMTBIT_S24_LE |
                    SNDRV_PCM_FMTBIT_S32_LE),
    },
    .capture = {
        .stream_name = "Capture",
        .channels_min = 2,
        .channels_max = 8,
        .rates = SNDRV_PCM_RATE_8000_192000,
        .formats = (SNDRV_PCM_FMTBIT_S8 |
                    SNDRV_PCM_FMTBIT_S16_LE |
                    SNDRV_PCM_FMTBIT_S20_3LE |
                    SNDRV_PCM_FMTBIT_S24_LE |
                    SNDRV_PCM_FMTBIT_S32_LE),
    },
};

// DAI 操作函数集
static const struct snd_soc_dai_ops rk_i2s_dai_ops = {
    .hw_params = rk_i2s_hw_params,   // 配置硬件参数
    .set_sysclk = rk_i2s_set_sysclk, // 配置系统时钟
    .set_fmt = rk_i2s_set_fmt,      // 配置数据格式
    .trigger = rk_i2s_trigger,      // 触发传输
    .startup = rk_i2s_startup,      // 启动流
    .shutdown = rk_i2s_shutdown,    // 关闭流
};
```

#### 3.1.3 I2S 时钟配置

```c
// sound/soc/rockchip/rockchip_i2s.c

// 设置系统时钟（MCLK）
static int rk_i2s_set_sysclk(struct snd_soc_dai *dai, int clk_id,
                              unsigned int freq, int dir)
{
    struct rk_i2s_dev *i2s = snd_soc_dai_get_drvdata(dai);
    int ret;
    
    dev_dbg(i2s->dev, "set_sysclk: freq=%u, dir=%d\n", freq, dir);
    
    // 设置 MCLK 频率
    ret = clk_set_rate(i2s->mclk, freq);
    if (ret) {
        dev_err(i2s->dev, "Failed to set mclk rate %u: %d\n", freq, ret);
        return ret;
    }
    
    i2s->mclk_freq = freq;
    
    return 0;
}

// 配置硬件参数（核心函数）
static int rk_i2s_hw_params(struct snd_pcm_substream *substream,
                              struct snd_pcm_hw_params *params,
                              struct snd_soc_dai *dai)
{
    struct rk_i2s_dev *i2s = snd_soc_dai_get_drvdata(dai);
    unsigned int val = 0;
    unsigned int mdiv = 1;
    unsigned int bdiv = 1;
    unsigned int rate = params_rate(params);
    unsigned int ch = params_channels(params);
    unsigned int width = params_width(params);
    unsigned int bclk_rate = rate * ch * width;  // BCLK = 采样率 × 通道数 × 位宽
    unsigned int mask, ret;
    
    dev_dbg(i2s->dev, "hw_params: rate=%u, ch=%u, width=%u, bclk=%u\n",
            rate, ch, width, bclk_rate);
    
    // 1. 配置通道数
    if (ch > 2) {
        // 多通道模式（TDM）
        val |= I2S_TXCR_TDM_MODE;
        val |= I2S_TXCR_CHN_8;       // 8 通道
    } else {
        val |= I2S_TXCR_CHN_2;       // 2 通道（立体声）
    }
    
    // 2. 配置采样位宽
    switch (width) {
    case 8:
        val |= I2S_TXCR_VDW(8);
        break;
    case 16:
        val |= I2S_TXCR_VDW(16);
        break;
    case 20:
        val |= I2S_TXCR_VDW(20);
        break;
    case 24:
        val |= I2S_TXCR_VDW(24);
        break;
    case 32:
        val |= I2S_TXCR_VDW(32);
        break;
    default:
        dev_err(i2s->dev, "unsupported width: %u\n", width);
        return -EINVAL;
    }
    
    // 3. 写入 TX/RX 控制寄存器
    if (substream->stream == SNDRV_PCM_STREAM_PLAYBACK) {
        regmap_update_bits(i2s->regmap, I2S_TXCR,
                           I2S_TXCR_TDM_MODE_MASK | I2S_TXCR_VDW_MASK |
                           I2S_TXCR_CHN_MASK, val);
    } else {
        regmap_update_bits(i2s->regmap, I2S_RXCR,
                           I2S_RXCR_TDM_MODE_MASK | I2S_RXCR_VDW_MASK |
                           I2S_RXCR_CHN_MASK, val);
    }
    
    // 4. 计算并配置时钟分频
    // MCLK 分频得到 BCLK，BCLK 分频得到 LRCK
    // 公式：MCLK / mdiv = BCLK, BCLK / bdiv = LRCK
    // 典型配置：MCLK = 256*FS, BCLK = 64*FS (2ch*32bit)
    
    if (i2s->mclk_freq == 0) {
        dev_err(i2s->dev, "mclk not configured\n");
        return -EINVAL;
    }
    
    // 计算 MCLK 分频比
    mdiv = i2s->mclk_freq / bclk_rate;
    if (mdiv == 0 || i2s->mclk_freq % bclk_rate != 0) {
        dev_warn(i2s->dev, "mclk(%u) not divisible by bclk(%u)\n",
                 i2s->mclk_freq, bclk_rate);
        // 尝试找到最接近的分频比
        mdiv = DIV_ROUND_UP(i2s->mclk_freq, bclk_rate);
    }
    
    // 计算 BCLK 分频比（得到 LRCK）
    bdiv = bclk_rate / rate;
    if (bdiv == 0 || bclk_rate % rate != 0) {
        dev_err(i2s->dev, "bclk(%u) not divisible by rate(%u)\n",
                bclk_rate, rate);
        return -EINVAL;
    }
    
    // 写入时钟分频寄存器
    regmap_update_bits(i2s->regmap, I2S_CLKDIV,
                       I2S_CLKDIV_TXM_MASK | I2S_CLKDIV_RXM_MASK |
                       I2S_CLKDIV_TXB_MASK | I2S_CLKDIV_RXB_MASK,
                       I2S_CLKDIV_TXM(mdiv) | I2S_CLKDIV_RXM(mdiv) |
                       I2S_CLKDIV_TXB(bdiv) | I2S_CLKDIV_RXB(bdiv));
    
    dev_dbg(i2s->dev, "mclk=%u, bclk=%u, rate=%u, mdiv=%u, bdiv=%u\n",
            i2s->mclk_freq, bclk_rate, rate, mdiv, bdiv);
    
    return 0;
}

// 触发传输（start/stop/pause）
static int rk_i2s_trigger(struct snd_pcm_substream *substream, int cmd,
                          struct snd_soc_dai *dai)
{
    struct rk_i2s_dev *i2s = snd_soc_dai_get_drvdata(dai);
    unsigned int xfer_val = 0;
    unsigned int dmacr_val = 0;
    int ret = 0;
    
    switch (cmd) {
    case SNDRV_PCM_TRIGGER_START:
    case SNDRV_PCM_TRIGGER_RESUME:
    case SNDRV_PCM_TRIGGER_PAUSE_RELEASE:
        // 启动传输
        if (substream->stream == SNDRV_PCM_STREAM_PLAYBACK) {
            xfer_val |= I2S_XFER_TXS_START;  // 启动 TX
            dmacr_val |= I2S_DMACR_TDE;      // 使能 TX DMA
        } else {
            xfer_val |= I2S_XFER_RXS_START;  // 启动 RX
            dmacr_val |= I2S_DMACR_RDE;      // 使能 RX DMA
        }
        break;
        
    case SNDRV_PCM_TRIGGER_STOP:
    case SNDRV_PCM_TRIGGER_SUSPEND:
    case SNDRV_PCM_TRIGGER_PAUSE_PUSH:
        // 停止传输
        if (substream->stream == SNDRV_PCM_STREAM_PLAYBACK) {
            xfer_val |= I2S_XFER_TXS_STOP;   // 停止 TX
            dmacr_val &= ~I2S_DMACR_TDE;     // 禁用 TX DMA
        } else {
            xfer_val |= I2S_XFER_RXS_STOP;   // 停止 RX
            dmacr_val &= ~I2S_DMACR_RDE;     // 禁用 RX DMA
        }
        break;
        
    default:
        ret = -EINVAL;
        break;
    }
    
    if (ret == 0) {
        // 写入 DMA 控制寄存器
        if (dmacr_val)
            regmap_update_bits(i2s->regmap, I2S_DMACR,
                               I2S_DMACR_TDE | I2S_DMACR_RDE, dmacr_val);
        
        // 写入传输控制寄存器
        regmap_update_bits(i2s->regmap, I2S_XFER,
                           I2S_XFER_TXS_MASK | I2S_XFER_RXS_MASK, xfer_val);
    }
    
    return ret;
}
```

### 3.2 DMA 音频传输

```c
// sound/soc/rockchip/rockchip_i2s.c

// DMA 引擎 PCM 注册
static int rk_i2s_dai_probe(struct snd_soc_dai *dai)
{
    struct rk_i2s_dev *i2s = snd_soc_dai_get_drvdata(dai);
    
    // 配置 DMA 参数
    // Playback DMA
    i2s->playback_dma_data.addr = i2s->playback_dma_param.addr;
    i2s->playback_dma_data.addr_width = i2s->playback_dma_param.addr_width;
    i2s->playback_dma_data.maxburst = i2s->playback_dma_param.maxburst;
    
    // Capture DMA
    i2s->capture_dma_data.addr = i2s->capture_dma_param.addr;
    i2s->capture_dma_data.addr_width = i2s->capture_dma_param.addr_width;
    i2s->capture_dma_data.maxburst = i2s->capture_dma_param.maxburst;
    
    // 注册 DMA 引擎 PCM
    snd_soc_dai_init_dma_data(dai, &i2s->playback_dma_data,
                              &i2s->capture_dma_data);
    
    return 0;
}

// 平台驱动 probe 中注册 DMA PCM
static int rk_i2s_probe(struct platform_device *pdev)
{
    struct rk_i2s_dev *i2s;
    struct resource *res;
    void __iomem *regs;
    int ret;
    
    i2s = devm_kzalloc(&pdev->dev, sizeof(*i2s), GFP_KERNEL);
    if (!i2s)
        return -ENOMEM;
    
    i2s->dev = &pdev->dev;
    
    // 1. 映射寄存器
    res = platform_get_resource(pdev, IORESOURCE_MEM, 0);
    regs = devm_ioremap_resource(&pdev->dev, res);
    if (IS_ERR(regs))
        return PTR_ERR(regs);
    i2s->regs = regs;
    
    // 2. 获取时钟
    i2s->hclk = devm_clk_get(&pdev->dev, "hclk");
    if (IS_ERR(i2s->hclk))
        return PTR_ERR(i2s->hclk);
    
    i2s->mclk = devm_clk_get(&pdev->dev, "mclk");
    if (IS_ERR(i2s->mclk))
        return PTR_ERR(i2s->mclk);
    
    // 3. 使能时钟
    ret = clk_prepare_enable(i2s->hclk);
    if (ret)
        return ret;
    
    ret = clk_prepare_enable(i2s->mclk);
    if (ret)
        goto err_disable_hclk;
    
    // 4. 获取 DMA 通道
    ret = devm_snd_dmaengine_pcm_register(&pdev->dev, NULL, 0);
    if (ret)
        goto err_disable_mclk;
    
    // 5. 注册 ASoC 组件和 DAI
    ret = devm_snd_soc_register_component(&pdev->dev,
                                          &rk_i2s_component,
                                          &rk_i2s_dai, 1);
    if (ret)
        goto err_disable_mclk;
    
    return 0;
    
err_disable_mclk:
    clk_disable_unprepare(i2s->mclk);
err_disable_hclk:
    clk_disable_unprepare(i2s->hclk);
    return ret;
}
```

### 3.3 RK3588 PDM 控制器驱动（数字麦克风）

**驱动文件**：`sound/soc/rockchip/rockchip_pdm.c`

```c
// sound/soc/rockchip/rockchip_pdm.c

struct rk_pdm_dev {
    struct device *dev;
    struct clk *mclk;
    struct clk *hclk;
    void __iomem *regs;
    struct regmap *regmap;
    
    // DMA
    struct snd_dmaengine_dai_dma_data capture_dma_data;
    
    // 配置
    unsigned int clk_rate;
    int channels;                    // 通道数（PDM 通常 2~8 通道）
    int clk_out;                     // 输出时钟模式
    int sample_rate;
    int sample_bits;
};

// PDM 寄存器定义
#define PDM_SYSCONFIG   0x0000      // 系统配置
#define PDM_CTRL0       0x0004      // 控制寄存器 0
#define PDM_CTRL1       0x0008      // 控制寄存器 1
#define PDM_CLK_CTRL    0x000C      // 时钟控制
#define PDM_HPF_CTRL    0x0010      // 高通滤波器控制
#define PDM_FIFO_CTRL   0x0014      // FIFO 控制
#define PDM_FIFO_STATUS 0x0018      // FIFO 状态
#define PDM_DMA_CTRL    0x001C      // DMA 控制
#define PDM_INT_CTRL    0x0020      // 中断控制
#define PDM_INT_STATUS  0x0024      // 中断状态
#define PDM_DATA0       0x0030      // 数据寄存器 0
#define PDM_DATA1       0x0034      // 数据寄存器 1
#define PDM_DATA2       0x0038      // 数据寄存器 2
#define PDM_DATA3       0x003C      // 数据寄存器 3

// PDM 驱动注册
static const struct snd_soc_component_driver rk_pdm_component = {
    .name = "rockchip-pdm",
};

static struct snd_soc_dai_driver rk_pdm_dai = {
    .probe = rk_pdm_dai_probe,
    .capture = {
        .stream_name = "Capture",
        .channels_min = 2,
        .channels_max = 8,
        .rates = SNDRV_PCM_RATE_8000_192000,
        .formats = (SNDRV_PCM_FMTBIT_S16_LE |
                    SNDRV_PCM_FMTBIT_S24_LE |
                    SNDRV_PCM_FMTBIT_S32_LE),
    },
    .ops = &rk_pdm_dai_ops,
};
```

### 3.4 调用链分析

```
Platform Driver 初始化调用链：

rk_i2s_probe()                              // 平台驱动入口
    ├── devm_ioremap_resource()             // 映射 I2S 寄存器
    ├── devm_clk_get()                      // 获取 MCLK/HCLK
    ├── clk_prepare_enable()                // 使能时钟
    ├── devm_snd_dmaengine_pcm_register()   // 注册 DMA PCM
    └── devm_snd_soc_register_component()   // 注册 ASoC 组件
            └── snd_soc_register_dai()      // 注册 DAI

音频流传输调用链（Playback）：

snd_pcm_writei()                            // ALSA 用户态 API
    └── snd_pcm_lib_write()                 // 内核态
            └── snd_pcm_lib_write1()
                    └── snd_dmaengine_pcm_trigger()
                            └── dmaengine_submit()          // 提交 DMA 描述符
                                    └── rk_i2s_trigger()    // 启动 I2S 传输
                                            └── regmap_write(I2S_XFER, START)

DMA 完成中断：

dma_complete_callback()                     // DMA 完成回调
    └── snd_dmaengine_pcm_pointer()         // 更新 PCM 指针
            └── snd_pcm_period_elapsed()    // 通知 ALSA 周期完成
```

---

## 4. ASoC Machine Driver 源码走读

### 4.1 RK3588 + RK809 Machine Driver

**驱动文件**：`sound/soc/rockchip/rockchip_rk809.c`

Machine Driver 是 ASoC 架构的"胶水层"，负责将 Codec Driver 和 Platform Driver 组合成完整的音频链路。

#### 4.1.1 核心结构体定义

```c
// sound/soc/rockchip/rockchip_rk809.c

struct rk809_card_data {
    struct snd_soc_card card;
    struct platform_device *pdev;
    struct clk *mclk;                    // MCLK 时钟
    struct gpio_desc *hp_det_gpio;       // 耳机检测 GPIO
    struct gpio_desc *spk_ctl_gpio;      // 喇叭控制 GPIO
    struct snd_soc_jack jack;            // 耳机插孔检测
    bool hp_inserted;                    // 耳机插入状态
};

// DAI 链路定义
static struct snd_soc_dai_link rk809_dai_links[] = {
    {
        .name = "rk809-hifi",
        .stream_name = "rk809-hifi",
        .cpu_dai_name = "i2s0",          // CPU DAI（RK3588 I2S0）
        .codec_dai_name = "rk817-hifi",  // Codec DAI（RK809）
        .codec_name = "rk817-codec",     // Codec 组件名
        .platform_name = "rockchip-i2s", // Platform 组件名
        .dai_fmt = SND_SOC_DAIFMT_I2S |   // I2S 格式
                   SND_SOC_DAIFMT_NB_NF | // 正常时钟极性
                   SND_SOC_DAIFMT_CBS_CFS, // CPU Slave, Codec Slave（实际由设备树决定）
        .ops = &rk809_ops,               // 链路操作函数
    },
};

// 声卡定义
static struct snd_soc_card rk809_card = {
    .name = "rk809-sound",
    .owner = THIS_MODULE,
    .dai_link = rk809_dai_links,
    .num_links = ARRAY_SIZE(rk809_dai_links),
    .controls = rk809_card_controls,
    .num_controls = ARRAY_SIZE(rk809_card_controls),
    .dapm_widgets = rk809_card_dapm_widgets,
    .num_dapm_widgets = ARRAY_SIZE(rk809_card_dapm_widgets),
    .dapm_routes = rk809_card_dapm_routes,
    .num_dapm_routes = ARRAY_SIZE(rk809_card_dapm_routes),
    .fully_routed = true,
};
```

#### 4.1.2 设备树音频节点解析

```dts
// arch/arm64/boot/dts/rockchip/rk3588-atk.dtsi（正点原子开发板）

/ {
    rk809_sound: rk809-sound {
        compatible = "simple-audio-card";
        simple-audio-card,name = "rockchip,rk809-codec";
        simple-audio-card,format = "i2s";
        simple-audio-card,mclk-fs = <256>;     // MCLK = 256 * FS
        
        // 主从模式配置
        simple-audio-card,bitclock-master = <&dailink0_master>;
        simple-audio-card,frame-master = <&dailink0_master>;
        
        simple-audio-card,cpu {
            sound-dai = <&i2s0>;
        };
        
        dailink0_master: simple-audio-card,codec {
            sound-dai = <&rk809_codec>;
        };
    };
};

&i2s0 {
    status = "okay";
    // I2S0 配置
    rockchip,clk-trm = <1>;            // 时钟输出方向
    rockchip,clk-out = <0>;            // 不输出时钟到外部
};

&rk809 {
    rk809_codec: codec {
        compatible = "rockchip,rk809-codec", "rockchip,rk817-codec";
        clocks = <&cru MCLK_I2S0_8CH>; // 使用 I2S0 MCLK
        clock-names = "mclk";
        
        // 喇叭控制 GPIO
        spk-ctl-gpios = <&gpio0 RK_PB7 GPIO_ACTIVE_HIGH>;
        
        // 耳机检测 GPIO
        hp-det-gpios = <&gpio0 RK_PC6 GPIO_ACTIVE_LOW>;
        
        // 麦克风偏置电压
        micbias-voltage = <0x5>;        // 2.5V
        
        // 音频路径默认配置
        playback-path = <RK817_PLAYBACK_PATH_HP>;  // 默认耳机输出
        capture-path = <RK817_CAPTURE_PATH_MIC>;   // 默认麦克风输入
        
        pinctrl-names = "default";
        pinctrl-0 = <&rk809_codec_pins>;
    };
};
```

#### 4.1.3 DAI 格式配置详解

```c
// sound/soc/rockchip/rockchip_rk809.c

static int rk809_hw_params(struct snd_pcm_substream *substream,
                             struct snd_pcm_hw_params *params)
{
    struct snd_soc_pcm_runtime *rtd = substream->private_data;
    struct rk809_card_data *priv = snd_soc_card_get_drvdata(rtd->card);
    unsigned int rate = params_rate(params);
    unsigned int mclk_freq = rate * 256;  // MCLK = 256 * FS（典型值）
    int ret;
    
    // 设置 MCLK 频率
    if (priv->mclk) {
        ret = clk_set_rate(priv->mclk, mclk_freq);
        if (ret) {
            dev_err(rtd->card->dev, "Failed to set mclk %u: %d\n",
                    mclk_freq, ret);
            return ret;
        }
    }
    
    return 0;
}

// DAI 链路操作函数
static const struct snd_soc_ops rk809_ops = {
    .hw_params = rk809_hw_params,
    .startup = rk809_startup,
    .shutdown = rk809_shutdown,
};

// 耳机插孔检测
static int rk809_jack_detect(struct rk809_card_data *priv)
{
    struct snd_soc_jack *jack = &priv->jack;
    int ret;
    
    // 初始化 jack 检测
    ret = snd_soc_card_jack_new(&priv->card, "Headset Jack",
                                SND_JACK_HEADPHONE | SND_JACK_MICROPHONE |
                                SND_JACK_BTN_0 | SND_JACK_BTN_1 |
                                SND_JACK_BTN_2,
                                &priv->jack, NULL, 0);
    if (ret)
        return ret;
    
    // 注册 GPIO 检测（如果配置了 hp-det-gpios）
    if (priv->hp_det_gpio) {
        ret = snd_soc_jack_add_gpios(jack, 1,
                                     &rk809_hp_jack_gpio);
        if (ret)
            return ret;
    }
    
    return 0;
}

// 耳机插入/拔出事件处理
static void rk809_hp_event(struct work_struct *work)
{
    struct rk809_card_data *priv = container_of(work,
                                                  struct rk809_card_data,
                                                  hp_work);
    bool inserted = gpiod_get_value_cansleep(priv->hp_det_gpio);
    
    if (inserted != priv->hp_inserted) {
        priv->hp_inserted = inserted;
        
        if (inserted) {
            // 耳机插入：关闭喇叭，开启耳机
            snd_soc_dapm_disable_pin(&priv->card->dapm, "Speaker");
            snd_soc_dapm_enable_pin(&priv->card->dapm, "Headphone");
        } else {
            // 耳机拔出：关闭耳机，开启喇叭
            snd_soc_dapm_disable_pin(&priv->card->dapm, "Headphone");
            snd_soc_dapm_enable_pin(&priv->card->dapm, "Speaker");
        }
        
        snd_soc_dapm_sync(&priv->card->dapm);
    }
}
```

### 4.2 simple-audio-card 通用 Machine Driver

**驱动文件**：`sound/soc/generic/simple-card.c`

对于标准配置，Linux 内核提供了通用的 simple-audio-card 驱动，无需编写专用 Machine Driver。

```c
// sound/soc/generic/simple-card.c

// simple-card 解析设备树并自动创建 DAI 链路
static int asoc_simple_card_probe(struct platform_device *pdev)
{
    struct simple_card_data *priv;
    struct device *dev = &pdev->dev;
    struct device_node *np = dev->of_node;
    struct device_node *cpu_np, *codec_np;
    struct snd_soc_dai_link_component *cpu_dai, *codec_dai;
    int ret;
    
    priv = devm_kzalloc(dev, sizeof(*priv), GFP_KERNEL);
    if (!priv)
        return -ENOMEM;
    
    // 解析设备树节点
    // 1. 获取 CPU DAI（RK3588 I2S）
    cpu_np = of_parse_phandle(np, "simple-audio-card,cpu", 0);
    if (!cpu_np)
        return -EINVAL;
    
    // 2. 获取 Codec DAI（RK809）
    codec_np = of_parse_phandle(np, "simple-audio-card,codec", 0);
    if (!codec_np)
        return -EINVAL;
    
    // 3. 解析格式配置
    priv->card.dai_link->dai_fmt = snd_soc_of_parse_daifmt(dev, np,
                                                              NULL);
    
    // 4. 解析 MCLK 配置
    of_property_read_u32(np, "simple-audio-card,mclk-fs",
                          &priv->mclk_fs);
    
    // 5. 注册声卡
    ret = devm_snd_soc_register_card(dev, &priv->card);
    if (ret)
        return ret;
    
    return 0;
}
```

### 4.3 调用链分析

```
Machine Driver 初始化调用链：

rk809_sound_probe()                         // Machine 驱动入口
    ├── snd_soc_of_parse_card_name()        // 解析声卡名称
    ├── snd_soc_of_parse_audio_routing()    // 解析 DAPM 路由
    ├── snd_soc_of_parse_audio_simple_widgets() // 解析 Widgets
    ├── snd_soc_register_card()             // 注册声卡
    │       ├── snd_soc_instantiate_card()  // 实例化声卡
    │       │       ├── soc_bind_dai_link() // 绑定 DAI 链路
    │       │       ├── soc_probe_component() // 探测组件
    │       │       ├── snd_soc_dapm_new_widgets() // 创建 Widgets
    │       │       └── snd_card_register() // 注册 ALSA 声卡
    │       └── 创建 /dev/snd/pcmC0D0p 等设备节点
    └── rk809_jack_detect()               // 初始化耳机检测

音频播放调用链（完整链路）：

aplay test.wav                              // 用户态
    └── snd_pcm_writei()                  // ALSA lib
            └── ioctl(SNDRV_PCM_IOCTL_WRITEI_FRAMES)
                    └── snd_pcm_lib_write()
                            └── soc_pcm_hw_params()
                                    ├── rk809_hw_params()       // Machine
                                    ├── rk817_hw_params()       // Codec
                                    └── rk_i2s_hw_params()      // Platform
                            └── soc_pcm_trigger(START)
                                    ├── rk817_trigger()         // Codec
                                    └── rk_i2s_trigger()        // Platform
                                            └── I2S 启动 DMA 传输
```

---

## 5. RK3588 GMAC 网卡驱动源码走读

### 5.1 RK3588 网卡架构概述

RK3588 集成了 **Synopsys DesignWare Cores Ethernet Quality-of-Service (DWC EQOS) MAC** 控制器，通过 RGMII/RMII 接口连接外部 PHY 芯片。

| 特性 | 配置 |
|------|------|
| MAC 控制器 | Synopsys DWC EQOS（GMAC） |
| 接口 | RGMII / RMII / MII |
| 速率 | 10/100/1000 Mbps |
| DMA | 多通道 DMA，支持 Scatter-Gather |
| 特性 | IEEE 1588 PTP、TSO、UFO、Checksum Offload |

**典型 PHY 芯片**：
- **RTL8211F** / **RTL8211E**（Realtek，RGMII to 1000BASE-T）
- **YT8531**（Motorcomm，国产替代）
- **IP101G**（IC Plus，百兆）

### 5.2 stmmac 驱动框架

**驱动文件**：`drivers/net/ethernet/stmicro/stmmac/`

Linux 内核使用 stmmac（STMicroelectronics MAC）驱动框架支持 Synopsys DWC EQOS MAC。

```
stmmac 驱动目录结构：
drivers/net/ethernet/stmicro/stmmac/
├── stmmac_main.c           // 主驱动：probe/remove/open/stop
├── stmmac_netdev.c         // net_device_ops 实现
├── stmmac_ethtool.c        // ethtool 接口
├── stmmac_mdio.c           // MDIO/MII 总线操作
├── stmmac_ptp.c            // PTP 1588 时间戳
├── stmmac_hwtstamp.c       // 硬件时间戳
├── stmmac_platform.c       // 平台驱动（RK3588 入口）
├── dwmac-rk.c              // Rockchip 特定配置
├── stmmac_dma.h            // DMA 描述符定义
├── stmmac.h                // 核心结构体
├── dwmac1000_core.c        // GMAC 1000 核心操作
├── dwmac1000_dma.c         // GMAC 1000 DMA 操作
├── dwmac4_core.c           // GMAC 4.x 核心操作（RK3588 使用）
├── dwmac4_dma.c            // GMAC 4.x DMA 操作
└── dwmac4_desc.c           // GMAC 4.x 描述符操作
```

#### 5.2.1 核心结构体定义

```c
// drivers/net/ethernet/stmicro/stmmac/stmmac.h

struct stmmac_priv {
    // 网络设备
    struct net_device *dev;
    struct device *device;           // 平台设备
    
    // MAC 寄存器
    void __iomem *ioaddr;            // MAC 基地址
    struct stmmac_mac_regs *mac_regs; // MAC 寄存器定义
    
    // DMA 相关
    void __iomem *dma_tx;            // TX DMA 寄存器
    void __iomem *dma_rx;            // RX DMA 寄存器
    struct stmmac_dma_ops *dma_ops;  // DMA 操作函数集
    struct stmmac_desc_ops *desc_ops; // 描述符操作函数集
    
    // 描述符环
    struct dma_desc *dma_tx ____cacheline_aligned_in_smp;
    struct dma_desc *dma_rx;
    dma_addr_t dma_tx_phy;
    dma_addr_t dma_rx_phy;
    
    // 缓冲区管理
    struct stmmac_tx_queue *tx_queue;
    struct stmmac_rx_queue *rx_queue;
    unsigned int dma_buf_sz;         // DMA 缓冲区大小
    unsigned int tx_coalesce_frames; // TX 聚合帧数
    unsigned int rx_coalesce_frames; // RX 聚合帧数
    
    // PHY 相关
    struct phy_device *phydev;       // PHY 设备
    struct mii_bus *mii;             // MDIO 总线
    int phy_addr;                    // PHY 地址
    int phy_interface;               // PHY 接口（RGMII/RMII）
    
    // 时钟
    struct clk *stmmac_clk;          // MAC 时钟
    struct clk *ptp_ref_clk;         // PTP 参考时钟
    
    // 网络统计
    struct stmmac_extra_stats xstats; // 扩展统计
    
    // 特性标志
    unsigned int hw_cap_support;     // 硬件能力
    unsigned int hwts_tx_en:1;       // TX 硬件时间戳
    unsigned int hwts_rx_en:1;       // RX 硬件时间戳
    unsigned int tso_en:1;           // TSO 使能
    unsigned int ufo_en:1;           // UFO 使能
    
    // NAPI
    struct napi_struct napi ____cacheline_aligned_in_smp;
    
    // 电源管理
    int wolopts;                     // Wake-on-LAN 选项
    u32 msg_enable;                  // 调试消息级别
};

// DMA 描述符（GMAC 4.x 格式）
struct dma_desc {
    // 读取格式（RX）
    union {
        struct {
            __le32 des0;            // 缓冲区 1 地址 / 时间戳低
            __le32 des1;            // 缓冲区 2 地址 / 时间戳高
            __le32 des2;            // 缓冲区 1 长度 / 控制
            __le32 des3;            // 缓冲区 2 长度 / 状态
        } read;
        // 写入格式（TX）
        struct {
            __le32 des0;            // 状态
            __le32 des1;            // 时间戳低
            __le32 des2;            // 时间戳高
            __le32 des3;            // 控制
        } write;
    };
};
```

#### 5.2.2 平台驱动 Probe

```c
// drivers/net/ethernet/stmicro/stmmac/stmmac_platform.c

static int stmmac_pltfr_probe(struct platform_device *pdev)
{
    struct plat_stmmacenet_data *plat_dat = NULL;
    struct stmmac_resources stmmac_res;
    struct device *dev = &pdev->dev;
    int ret;
    
    // 1. 获取平台资源（IO、IRQ、DMA）
    ret = stmmac_get_platform_resources(pdev, &stmmac_res);
    if (ret)
        return ret;
    
    // 2. 解析设备树配置
    plat_dat = stmmac_probe_config_dt(pdev, &stmmac_res.mac);
    if (IS_ERR(plat_dat))
        return PTR_ERR(plat_dat);
    
    // 3. 使能时钟
    ret = clk_prepare_enable(stmmac_res.clk);
    if (ret)
        goto err_remove_config_dt;
    
    // 4. 注册网络设备
    ret = stmmac_dvr_probe(dev, plat_dat, &stmmac_res);
    if (ret)
        goto err_disable_clk;
    
    return 0;
    
err_disable_clk:
    clk_disable_unprepare(stmmac_res.clk);
err_remove_config_dt:
    stmmac_remove_config_dt(pdev, plat_dat);
    return ret;
}

// Rockchip 特定配置
// drivers/net/ethernet/stmicro/stmmac/dwmac-rk.c

static int rk3588_gmac_probe(struct platform_device *pdev)
{
    struct plat_stmmacenet_data *plat_dat;
    struct rk_priv_data *bsp_priv;
    int ret;
    
    plat_dat = dev_get_platdata(&pdev->dev);
    if (!plat_dat)
        return -EINVAL;
    
    // 分配 Rockchip 私有数据
    bsp_priv = devm_kzalloc(&pdev->dev, sizeof(*bsp_priv), GFP_KERNEL);
    if (!bsp_priv)
        return -ENOMEM;
    
    // 1. 获取并配置 MAC 时钟
    bsp_priv->clk_mac = devm_clk_get(&pdev->dev, "stmmaceth");
    if (IS_ERR(bsp_priv->clk_mac))
        return PTR_ERR(bsp_priv->clk_mac);
    
    // 2. 获取 PHY 时钟
    bsp_priv->clk_phy = devm_clk_get(&pdev->dev, "phy");
    if (IS_ERR(bsp_priv->clk_phy))
        dev_warn(&pdev->dev, "No phy clock found\n");
    
    // 3. 配置 RGMII 引脚
    ret = rk_gmac_setup(pdev, plat_dat, bsp_priv);
    if (ret)
        return ret;
    
    // 4. 配置 PHY 复位 GPIO
    bsp_priv->phy_reset_gpio = devm_gpiod_get_optional(&pdev->dev,
                                                        "phy-reset",
                                                        GPIOD_OUT_HIGH);
    if (IS_ERR(bsp_priv->phy_reset_gpio))
        return PTR_ERR(bsp_priv->phy_reset_gpio);
    
    // 5. 设置平台数据回调
    plat_dat->bsp_priv = bsp_priv;
    plat_dat->fix_mac_speed = rk_fix_speed;
    plat_dat->init = rk_gmac_init;
    plat_dat->exit = rk_gmac_exit;
    
    return 0;
}
```

#### 5.2.3 net_device_ops 注册

```c
// drivers/net/ethernet/stmicro/stmmac/stmmac_main.c

static const struct net_device_ops stmmac_netdev_ops = {
    .ndo_open = stmmac_open,                    // 打开网卡
    .ndo_stop = stmmac_release,               // 关闭网卡
    .ndo_start_xmit = stmmac_xmit,            // 发送数据包
    .ndo_set_rx_mode = stmmac_set_rx_mode,    // 设置 RX 模式（多播/混杂）
    .ndo_set_mac_address = stmmac_set_mac,    // 设置 MAC 地址
    .ndo_validate_addr = eth_validate_addr,   // 验证 MAC 地址
    .ndo_do_ioctl = stmmac_ioctl,             // ioctl 接口
    .ndo_change_mtu = stmmac_change_mtu,      // 修改 MTU
    .ndo_tx_timeout = stmmac_tx_timeout,      // TX 超时处理
    #ifdef CONFIG_NET_POLL_CONTROLLER
    .ndo_poll_controller = stmmac_poll_controller,
    #endif
};

// 打开网卡
static int stmmac_open(struct net_device *dev)
{
    struct stmmac_priv *priv = netdev_priv(dev);
    int ret;
    
    // 1. 请求 IRQ
    ret = request_irq(dev->irq, stmmac_interrupt, IRQF_SHARED,
                      dev->name, dev);
    if (ret) {
        netdev_err(dev, "%s: Unable to request IRQ %d\n", __func__, dev->irq);
        return ret;
    }
    
    // 2. 初始化 DMA 描述符环
    ret = init_dma_desc_rings(dev, GFP_KERNEL);
    if (ret) {
        free_irq(dev->irq, dev);
        return ret;
    }
    
    // 3. 初始化 MAC 控制器
    stmmac_hw_setup(dev, true);
    
    // 4. 启动 PHY
    ret = stmmac_init_phy(dev);
    if (ret) {
        free_dma_desc_resources(priv);
        free_irq(dev->irq, dev);
        return ret;
    }
    
    // 5. 启动 NAPI
    napi_enable(&priv->napi);
    
    // 6. 使能 TX/RX
    stmmac_start_all_dma(priv);
    
    // 7. 设置链路状态
    netif_start_queue(dev);
    
    return 0;
}
```

### 5.3 NAPI 轮询机制

```c
// drivers/net/ethernet/stmicro/stmmac/stmmac_main.c

// NAPI 轮询函数
static int stmmac_napi_poll(struct napi_struct *napi, int budget)
{
    struct stmmac_priv *priv = container_of(napi, struct stmmac_priv, napi);
    int rx_work_done = 0;
    int tx_work_done = 0;
    
    // 1. 处理接收队列
    rx_work_done = stmmac_rx(priv, budget, DEFAULT_Q);
    
    // 2. 处理发送完成
    tx_work_done = stmmac_tx_clean(priv, DEFAULT_Q);
    
    // 3. 如果处理完所有预算，继续轮询
    if (rx_work_done >= budget) {
        return budget;
    }
    
    // 4. 退出 NAPI 模式，重新使能中断
    napi_complete_done(napi, rx_work_done);
    stmmac_enable_irq(priv);
    
    return rx_work_done;
}

// RX 处理函数
static int stmmac_rx(struct stmmac_priv *priv, int limit, u32 queue)
{
    struct stmmac_rx_queue *rx_q = &priv->rx_queue[queue];
    struct stmmac_chan *ch = &priv->channel[queue];
    int entry = rx_q->cur_rx;
    int count = 0;
    
    while (count < limit) {
        struct dma_desc *p = rx_q->dma_rx + entry;
        struct sk_buff *skb;
        int status;
        
        // 读取描述符状态
        status = priv->desc_ops->rx_status(priv, &priv->dev->stats,
                                           p);
        
        if (status == dma_own)
            break;  // DMA 仍拥有描述符，数据未就绪
        
        if (status == discard_frame) {
            // 丢弃错误帧
            priv->dev->stats.rx_errors++;
            goto rx_next;
        }
        
        // 获取对应的 sk_buff
        skb = rx_q->rx_skbuff[entry];
        if (!skb)
            goto rx_next;
        
        // 获取帧长度
        int frame_len = priv->desc_ops->get_rx_frame_len(p);
        
        // 分配新的 sk_buff 替换
        rx_q->rx_skbuff[entry] = netdev_alloc_skb_ip_align(priv->dev,
                                                             priv->dma_buf_sz);
        if (!rx_q->rx_skbuff[entry]) {
            // 分配失败，重用旧缓冲区
            rx_q->rx_skbuff[entry] = skb;
            goto rx_next;
        }
        
        // 映射新的 DMA 缓冲区
        dma_addr_t dma_addr = dma_map_single(priv->device,
                                               rx_q->rx_skbuff[entry]->data,
                                               priv->dma_buf_sz,
                                               DMA_FROM_DEVICE);
        
        // 更新描述符
        priv->desc_ops->prepare_rx_desc(priv, p, 0, priv->dma_buf_sz,
                                        DMA_FROM_DEVICE, 0);
        
        // 解映射旧缓冲区
        dma_unmap_single(priv->device,
                         rx_q->rx_skbuff_dma[entry],
                         frame_len, DMA_FROM_DEVICE);
        
        // 设置 sk_buff 长度
        skb_put(skb, frame_len);
        
        // 检查是否为大包（分散收集）
        if (priv->desc_ops->get_rx_owner(p) == dma_own) {
            // 需要处理下一个描述符
            // ...
        }
        
        // 提交给网络栈
        skb->protocol = eth_type_trans(skb, priv->dev);
        napi_gro_receive(&priv->napi, skb);  // GRO 接收
        
        priv->dev->stats.rx_packets++;
        priv->dev->stats.rx_bytes += frame_len;
        
    rx_next:
        entry = (entry + 1) % rx_q->dma_rx_sz;
        count++;
    }
    
    rx_q->cur_rx = entry;
    
    // 更新 RX 尾指针
    stmmac_set_rx_tail_ptr(priv, rx_q->dma_rx_phy + (entry * sizeof(struct dma_desc)),
                           queue);
    
    return count;
}
```

### 5.4 DMA 环描述符

```c
// drivers/net/ethernet/stmicro/stmmac/stmmac_dma.h

// GMAC 4.x DMA 描述符格式（Read 格式 - RX）
struct dma_desc {
    __le32 des0;  // RDES0: 缓冲区 1 地址 / 时间戳低 32 位
    __le32 des1;  // RDES1: 缓冲区 2 地址 / 时间戳高 32 位
    __le32 des2;  // RDES2: 缓冲区 1 长度 / 控制位
    __le32 des3;  // RDES3: 缓冲区 2 长度 / 状态位 / OWN 位
};

// RDES3 状态位定义（RX）
#define RDES3_OWN           BIT(31)     // OWN 位：1=DMA 拥有，0=CPU 拥有
#define RDES3_IOC           BIT(30)     // 中断完成
#define RDES3_BUF1V         BIT(24)     // 缓冲区 1 有效
#define RDES3_BUF2V         BIT(25)     // 缓冲区 2 有效
#define RDES3_LD            BIT(28)     // 最后一个描述符
#define RDES3_FD            BIT(29)     // 第一个描述符
#define RDES3_ES            BIT(15)     // 错误汇总
#define RDES3_PL_MASK       GENMASK(14, 0)  // 帧长度掩码

// TDES3 控制位定义（TX）
#define TDES3_OWN           BIT(31)     // OWN 位
#define TDES3_IOC           BIT(30)     // 中断完成
#define TDES3_LD            BIT(28)     // 最后一个描述符
#define TDES3_FD            BIT(29)     // 第一个描述符
#define TDES3_CIC           GENMASK(17, 16) // 校验和插入控制
#define TDES3_TSE           BIT(18)     // 时间戳使能
#define TDES3_THL           GENMASK(22, 19) // TCP 头长度
#define TDES3_TPL_MASK      GENMASK(17, 0)  // TCP 有效载荷长度

// DMA 操作函数集
struct stmmac_dma_ops {
    // 初始化
    int (*init)(void __iomem *ioaddr, int pbl, int fb, int mbps,
                int atds, int dma_tx, int dma_rx);
    // 描述符操作
    void (*dump_regs)(void __iomem *ioaddr);
    void (*dma_mode)(void __iomem *ioaddr, int txmode, int rxmode,
                     int rxfifosz);
    // TX/RX 控制
    void (*enable_dma_transmission)(void __iomem *ioaddr);
    void (*enable_dma_irq)(void __iomem *ioaddr);
    void (*disable_dma_irq)(void __iomem *ioaddr);
    void (*start_tx)(void __iomem *ioaddr);
    void (*stop_tx)(void __iomem *ioaddr);
    void (*start_rx)(void __iomem *ioaddr);
    void (*stop_rx)(void __iomem *ioaddr);
    // 中断状态
    int (*dma_interrupt)(void __iomem *ioaddr,
                         struct stmmac_extra_stats *x);
    // 描述符地址设置
    void (*set_tx_tail_ptr)(void __iomem *ioaddr, u32 tail_ptr, u32 chan);
    void (*set_rx_tail_ptr)(void __iomem *ioaddr, u32 tail_ptr, u32 chan);
};

// 描述符操作函数集
struct stmmac_desc_ops {
    // RX 描述符操作
    int (*get_rx_status)(struct stmmac_priv *priv, void *data,
                         struct dma_desc *p);
    int (*get_rx_frame_len)(struct dma_desc *p);
    void (*init_rx_desc)(struct dma_desc *p, int disable_rx_ic,
                         int mode, int end);
    void (*prepare_rx_desc)(struct stmmac_priv *priv, struct dma_desc *p,
                            int disable_rx_ic, int buf_len,
                            int mode, int end);
    void (*set_rx_owner)(struct dma_desc *p);
    int (*get_rx_owner)(struct dma_desc *p);
    void (*set_rx_timestamp_status)(struct dma_desc *p, int status);
    int (*get_rx_timestamp_status)(struct dma_desc *p);
    
    // TX 描述符操作
    void (*init_tx_desc)(struct dma_desc *p, int mode, int end);
    void (*prepare_tx_desc)(struct stmmac_priv *priv,
                            struct dma_desc *p, int is_fs, int len,
                            int csum_flag, int mode);
    void (*set_tx_owner)(struct dma_desc *p);
    int (*get_tx_owner)(struct dma_desc *p);
    void (*release_tx_desc)(struct stmmac_priv *priv,
                            struct dma_desc *p, int mode);
    int (*get_tx_ls)(struct dma_desc *p);
    void (*set_tx_ic)(struct dma_desc *p);
    void (*set_tx_timestamp_status)(struct dma_desc *p);
    int (*get_tx_timestamp_status)(struct dma_desc *p);
    void (*set_tx_vlan_tag)(struct dma_desc *p, u16 vlan_tag);
    void (*set_tx_buffer_len)(struct dma_desc *p, int len);
};
```

### 5.5 RK3588 网口 PHY 配置

```dts
// arch/arm64/boot/dts/rockchip/rk3588-atk.dtsi

&gmac1 {
    phy-mode = "rgmii";
    clock_in_out = "input";
    
    snps,reset-gpio = <&gpio0 RK_PB7 GPIO_ACTIVE_LOW>;
    snps,reset-active-low;
    snps,reset-delays-us = <0 10000 50000>;
    
    assigned-clocks = <&cru SCLK_GMAC1_RX_TX>;
    assigned-clock-rates = <0>; /* Remove RGMII TX clock delay */
    
    tx_delay = <0x4f>;
    rx_delay = <0x2d>;
    
    phy-handle = <&phy1>;
    status = "okay";
};

&mdio1 {
    phy1: ethernet-phy@1 {
        compatible = "ethernet-phy-id001c.c916",
                     "ethernet-phy-ieee802.3-c22";
        reg = <0x1>;                    // PHY 地址 = 1
        realtek,clkout-disable;       // 禁用 PHY 输出时钟
        realtek,rgmii-txid-delay;     // RGMII TX 内部延迟
        realtek,rgmii-rxid-delay;     // RGMII RX 内部延迟
    };
};
```

**RTL8211F PHY 驱动**：

```c
// drivers/net/phy/realtek.c

static int rtl8211f_config_init(struct phy_device *phydev)
{
    int ret;
    u16 val;
    
    // 1. 配置 RGMII 延迟
    ret = phy_write(phydev, RTL8211F_PAGE_SELECT, RTL8211F_PAGE_0xd08);
    if (ret)
        return ret;
    
    val = phy_read(phydev, RTL8211F_RGMIICRTL);
    val |= RTL8211F_TX_DELAY;           // 使能 TX 延迟
    val |= RTL8211F_RX_DELAY;           // 使能 RX 延迟
    ret = phy_write(phydev, RTL8211F_RGMIICRTL, val);
    if (ret)
        return ret;
    
    // 2. 恢复默认页
    ret = phy_write(phydev, RTL8211F_PAGE_SELECT, RTL8211F_PAGE_0);
    if (ret)
        return ret;
    
    // 3. 配置 LED
    rtl8211f_config_led(phydev);
    
    return 0;
}

static struct phy_driver realtek_drvs[] = {
    {
        .phy_id         = 0x001cc916,   // RTL8211F PHY ID
        .phy_id_mask    = 0x001fffff,
        .name           = "RTL8211F Gigabit Ethernet",
        .features       = PHY_GBIT_FEATURES,
        .flags          = PHY_HAS_INTERRUPT,
        .config_init    = rtl8211f_config_init,
        .config_aneg    = genphy_config_aneg,
        .read_status    = genphy_read_status,
        .suspend        = genphy_suspend,
        .resume         = genphy_resume,
    },
};
```

### 5.6 调用链分析

```
GMAC 驱动初始化调用链：

stmmac_pltfr_probe()                        // 平台驱动入口
    ├── stmmac_get_platform_resources()     // 获取 IO/IRQ/DMA 资源
    ├── stmmac_probe_config_dt()          // 解析设备树
    │       ├── of_get_mac_address()      // 获取 MAC 地址
    │       ├── of_get_phy_mode()         // 获取 PHY 模式（RGMII）
    │       └── rk3588_gmac_probe()       // Rockchip 特定配置
    ├── clk_prepare_enable()              // 使能 MAC 时钟
    └── stmmac_dvr_probe()                // 核心驱动 probe
            ├── alloc_etherdev()          // 分配 net_device
            ├── stmmac_hw_init()          // 初始化 MAC 硬件
            ├── stmmac_mdio_register()    // 注册 MDIO 总线
            ├── register_netdev()         // 注册网络设备
            └── netif_napi_add()          // 注册 NAPI

网络包发送调用链：

stmmac_xmit()                               // ndo_start_xmit
    ├── stmmac_tso_xmit()                 // TSO 发送（大包）
    │       └── stmmac_prepare_tx_desc()  // 准备 TX 描述符
    └── stmmac_normal_xmit()              // 普通发送
            ├── dma_map_single()          // 映射 DMA 缓冲区
            ├── stmmac_set_tx_owner()     // 设置 OWN 位
            └── stmmac_enable_dma_transmission() // 启动 DMA

网络包接收调用链：

stmmac_interrupt()                          // 中断处理
    ├── status = stmmac_dma_interrupt()   // 读取 DMA 状态
    └── napi_schedule(&priv->napi)          // 调度 NAPI
            └── stmmac_napi_poll()        // NAPI 轮询
                    ├── stmmac_rx()       // 处理 RX 描述符
                    │       └── napi_gro_receive() // 提交给网络栈
                    └── stmmac_tx_clean() // 清理 TX 描述符
```

---

## 6. RK3588 USB3.0 / PCIe 控制器简介

### 6.1 USB3.0 DWC3 控制器

**驱动文件**：`drivers/usb/dwc3/`

RK3588 集成了 **Synopsys DesignWare USB3.0 (DWC3)** 控制器，支持：
- USB 3.0 SuperSpeed (5Gbps)
- USB 2.0 HighSpeed (480Mbps)
- Host/Device/DRD（Dual Role Device）模式
- 最多 3 个 USB3.0 控制器 + 2 个 USB2.0 控制器

```
DWC3 驱动目录结构：
drivers/usb/dwc3/
├── core.c                    // 核心驱动
├── core.h                    // 核心结构体
├── host.c                    // Host 模式（XHCI）
├── gadget.c                  // Device 模式（Gadget）
├── drd.c                     // Dual Role 切换
├── ep0.c                     // 端点 0 控制
├── debug.c                   // 调试
├── debugfs.c                 // DebugFS
├── dwc3-of-simple.c          // 简单平台驱动
├── dwc3-rockchip.c           // Rockchip 特定配置
└── dwc3-qcom.c               // Qualcomm 特定配置
```

**RK3588 USB 设备树节点**：

```dts
// arch/arm64/boot/dts/rockchip/rk3588.dtsi

usbdrd3_0: usb@fc000000 {
    compatible = "rockchip,rk3588-dwc3", "snps,dwc3";
    reg = <0x0 0xfc000000 0x0 0x400000>;
    interrupts = <GIC_SPI 169 IRQ_TYPE_LEVEL_HIGH>;
    clocks = <&cru REF_CLK_USB3OTG0>, <&cru SUSPEND_CLK_USB3OTG0>;
    clock-names = "ref", "suspend";
    resets = <&cru SRST_USB3OTG0>;
    reset-names = "usb3-otg";
    status = "disabled";
    
    // DWC3 子节点
    dwc3_0: dwc3@fc000000 {
        compatible = "snps,dwc3";
        reg = <0x0 0xfc000000 0x0 0x100000>;
        interrupts = <GIC_SPI 169 IRQ_TYPE_LEVEL_HIGH>;
        dr_mode = "otg";               // Host/Device/OTG 模式
        usb3-lpm-capable;              // USB3.0 LPM 低功耗
        snps,dis_u2_susphy_quirk;      // 禁用 U2 suspend phy
        snps,dis_enblslpm_quirk;       // 禁用 LPM
        status = "disabled";
    };
};

usbdrd3_1: usb@fc400000 { /* USB3.0 OTG1 */ };
usbhost3_0: usb@fc800000 { /* USB3.0 Host0 */ };
```

**DWC3 核心结构体**：

```c
// drivers/usb/dwc3/core.h

struct dwc3 {
    struct usb_gadget gadget;        // USB Gadget 结构体
    struct usb_gadget_driver *gadget_driver;
    
    struct xhci_hcd *xhci;           // XHCI Host 控制器
    struct device *dev;
    struct platform_device *pdev;
    
    void __iomem *regs;              // 寄存器基地址
    struct dwc3_event_buffer **ev_buf; // 事件缓冲区
    struct dwc3_ep *eps;             // 端点数组
    
    // 配置
    enum usb_device_speed maximum_speed;
    enum usb_dr_mode dr_mode;        // 双角色模式
    u32 num_eps;                     // 端点数量
    
    // 特性标志
    unsigned lpm_capable:1;
    unsigned is_selfpowered:1;
    unsigned needs_fifo_resize:1;
    
    // 时钟/复位
    struct clk *clks[DWC3_MAX_CLOCKS];
    struct reset_control *resets;
    
    // 电源管理
    struct regulator *usb3_generic_phy;
    struct regulator *usb2_generic_phy;
};
```

### 6.2 PCIe3.0 控制器

**驱动文件**：`drivers/pci/controller/dwc/pcie-dw-rockchip.c`

RK3588 集成了 **Synopsys DesignWare PCIe 3.0 (DWC PCIe)** 控制器：
- 2 组 PCIe 3.0 控制器（各支持 1/2/4 lanes）
- 支持 Root Complex（RC）和 Endpoint（EP）模式
- 支持 Gen3 x4（8GT/s × 4 lanes = 32Gbps）
- 支持 MSI/MSI-X 中断
- 支持 SR-IOV

```
PCIe 驱动目录结构：
drivers/pci/controller/dwc/
├── pcie-designware.c         // DWC 核心
├── pcie-designware.h         // 核心头文件
├── pcie-designware-ep.c      // Endpoint 模式
├── pcie-designware-host.c    // Host 模式
├── pcie-dw-rockchip.c        // Rockchip 特定配置
├── pcie-dw-plat.c            // 平台设备
└── ...
```

**RK3588 PCIe 设备树节点**：

```dts
// arch/arm64/boot/dts/rockchip/rk3588.dtsi

pcie3x4: pcie@fe150000 {
    compatible = "rockchip,rk3588-pcie", "snps,dw-pcie";
    reg = <0x0 0xfe150000 0x0 0x100000>,  // DBI 寄存器
          <0x0 0xf0000000 0x0 0x200000>;  // Config 空间
    reg-names = "dbi", "config";
    
    // 中断
    interrupts = <GIC_SPI 263 IRQ_TYPE_LEVEL_HIGH>;
    interrupt-names = "msi";
    
    // 时钟
    clocks = <&cru REF_CLK_PCIE3>, <&cru PCLK_PCIE3>;
    clock-names = "ref", "pclk";
    
    // 复位
    resets = <&cru SRST_PCIE3>, <&cru SRST_PCIE3_PWRUP>;
    reset-names = "core", "pwrup";
    
    // PHY
    phys = <&pcie30phy>;
    phy-names = "pcie-phy";
    
    // 总线配置
    bus-range = <0x0 0x1f>;
    ranges = <0x82000000 0x0 0xf0200000 0x0 0xf0200000 0x0 0x1e00000>;
    
    status = "disabled";
};

pcie30phy: pcie-phy@fe150000 {
    compatible = "rockchip,rk3588-pcie3-phy";
    reg = <0x0 0xfe150000 0x0 0x10000>;
    clocks = <&cru REF_CLK_PCIE3>;
    clock-names = "refclk";
    resets = <&cru SRST_PCIE3PHY>;
    reset-names = "phy";
    status = "disabled";
};
```

**DWC PCIe 核心结构体**：

```c
// drivers/pci/controller/dwc/pcie-designware.h

struct dw_pcie {
    struct device *dev;
    void __iomem *dbi_base;          // DBI（Data Bus Interface）基地址
    void __iomem *dbi_base2;         // DBI2（用于 EP 模式）
    void __iomem *atu_base;          // Address Translation Unit
    
    // 资源
    struct resource *mem;            // 内存资源
    struct resource *io;             // IO 资源
    struct resource *cfg;            // 配置空间资源
    
    // 链路状态
    u32 lanes;                       // 链路宽度（1/2/4/8/16）
    u32 link_gen;                    // 链路速率（Gen1/2/3/4）
    enum dw_pcie_device_mode mode;   // RC/EP 模式
    
    // 操作函数集
    struct dw_pcie_ops *ops;
    
    // Host 相关
    struct pcie_port pp;
    
    // EP 相关
    struct dw_pcie_ep ep;
    
    // 物理层
    struct phy **phy;
    u32 num_lanes;
    
    // 电源管理
    struct clk *clks[DW_PCIE_NUM_CORE_CLKS];
    struct reset_control *resets;
};

struct dw_pcie_ops {
    u32 (*read_dbi)(struct dw_pcie *pci, void __iomem *base,
                    u32 reg, size_t size);
    void (*write_dbi)(struct dw_pcie *pci, void __iomem *base,
                      u32 reg, size_t size, u32 val);
    int (*link_up)(struct dw_pcie *pci);
    int (*start_link)(struct dw_pcie *pci);
    void (*stop_link)(struct dw_pcie *pci);
};
```

### 6.3 设备树资源分配

```dts
// arch/arm64/boot/dts/rockchip/rk3588-atk.dtsi

// PCIe3x4 配置（RC 模式，连接 NVMe SSD）
&pcie3x4 {
    status = "okay";
    
    // 复位 GPIO（用于外设复位）
    reset-gpios = <&gpio0 RK_PB6 GPIO_ACTIVE_HIGH>;
    
    // 电源控制
    vpcie3v3-supply = <&vcc3v3_pcie>;
    
    // 设备树子节点（自动枚举）
};

// PCIe3x2 配置（RC 模式，连接网卡/扩展卡）
&pcie3x2 {
    status = "okay";
    reset-gpios = <&gpio0 RK_PB7 GPIO_ACTIVE_HIGH>;
    vpcie3v3-supply = <&vcc3v3_pcie>;
};

// USB3.0 OTG 配置（Device 模式，用于 ADB/Fastboot）
&usbdrd3_0 {
    status = "okay";
};

&dwc3_0 {
    status = "okay";
    dr_mode = "peripheral";          // Device 模式
};

// USB3.0 Host 配置（连接 U 盘/摄像头）
&usbhost3_0 {
    status = "okay";
};
```

### 6.4 调试命令

```bash
# USB 调试
lsusb                           # 列出 USB 设备
lsusb -t                        # USB 拓扑树
cat /sys/kernel/debug/usb/devices

# PCIe 调试
lspci                           # 列出 PCIe 设备
lspci -vv                       # 详细信息
lspci -x                        # 配置空间转储
cat /sys/bus/pci/devices/0000:01:00.0/config | xxd

# 查看设备树节点
cat /proc/device-tree/aliases/usb0
find /proc/device-tree -name "*pcie*" -o -name "*usb*"
```

---

## 附录：RK3588 音频 + 网卡面试速查表

### A. 音频子系统速查

| 问题 | 答案 |
|------|------|
| RK3588 有几路 I2S？ | 8 通道（I2S0~I2S7） |
| RK3588 音频 Codec 典型型号？ | RK809（PMIC+Codec combo） |
| ASoC 三件套？ | Codec Driver / Platform Driver / Machine Driver |
| RK809 Codec 驱动文件？ | `sound/soc/codecs/rk817_codec.c` |
| RK3588 I2S 驱动文件？ | `sound/soc/rockchip/rockchip_i2s.c` |
| Machine Driver 典型文件？ | `sound/soc/rockchip/rockchip_rk809.c` |
| DAPM 作用？ | Dynamic Audio Power Management，动态电源管理 |
| MCLK 典型频率？ | 256 × FS（如 48kHz → 12.288MHz） |
| BCLK 计算公式？ | 采样率 × 通道数 × 位宽 |
| DMA 传输注册函数？ | `snd_dmaengine_pcm_register()` |

### B. 网卡子系统速查

| 问题 | 答案 |
|------|------|
| RK3588 MAC 控制器型号？ | Synopsys DWC EQOS（GMAC） |
| stmmac 驱动目录？ | `drivers/net/ethernet/stmicro/stmmac/` |
| RK3588 网卡 PHY 典型型号？ | RTL8211F / RTL8211E / YT8531 |
| NAPI 轮询函数？ | `stmmac_napi_poll()` |
| RX 处理函数？ | `stmmac_rx()` |
| TX 发送函数？ | `stmmac_xmit()` |
| DMA 描述符环初始化？ | `init_dma_desc_rings()` |
| PHY 地址设备树属性？ | `reg = <0x1>` |
| RGMII 延迟配置？ | `tx_delay` / `rx_delay` |
| 网卡中断处理？ | `stmmac_interrupt()` → `napi_schedule()` |

### C. USB/PCIe 速查

| 问题 | 答案 |
|------|------|
| RK3588 USB3.0 控制器？ | Synopsys DWC3 |
| DWC3 驱动目录？ | `drivers/usb/dwc3/` |
| RK3588 PCIe 控制器？ | Synopsys DWC PCIe 3.0 |
| PCIe 驱动目录？ | `drivers/pci/controller/dwc/` |
| USB OTG 模式配置？ | `dr_mode = "otg"/"host"/"peripheral"` |
| PCIe RC/EP 模式配置？ | 设备树 `compatible` + 驱动 `mode` |

---

*本文档为嵌入式 Linux 设备驱动开发面试完全指南 Part 2c*
*聚焦 RK3588 平台音频（ASoC）与网卡（GMAC）控制器源码级分析*
*配合 Part 1（基础理论）、Part 2a/2b（Camera/DRM 源码走读）使用*
