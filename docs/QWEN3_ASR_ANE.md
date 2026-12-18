# Qwen3-ASR 1.7B · ANE

在 **Settings → Voice Input** 选择本地服务（MLX Local），再从 **Backend** 选择 **Qwen3-ASR 1.7B · ANE**。需要 Apple silicon 和 macOS 15 或更高版本。首次听写在后台加载模型，之后复用已加载的模型。Core ML 使用 `.cpuAndNeuralEngine`，允许 CPU 参与执行。此后端采用逐 token 解码，GPU 草稿关闭。MLX 是默认后端。

## 准备模型

AirType 通过 **Import Folder…** 导入独立发布的模型文件夹。本地已有的编译包也可以直接导入。AirType 的导入、编译和听写均使用系统 Core ML，无需 Python 环境。

模型是 [Standard ASR 通用 1.7B LUT8 导出](https://github.com/standard-voice/std_qwen3asr_ane/tree/b7e3906)，导出器固定到 `b7e39069e59e29745dfe97471ff0d035b276b8c6`，原始 Qwen checkpoint 固定到 `7278e1e70fe206f11671096ffdd38061171dd6e5`。decoder 和 LM head 均为 8-bit LUT。模型权重单独分发。

如果需要从原始权重准备一份供用户导入的模型，模型发布者可以用上游工具下载、转换和编译。uv 自动准备转换环境。将 `status` 显示的模型文件夹交给用户即可。

```sh
uv tool install 'std-qwen3asr-ane @ git+https://github.com/standard-voice/std_qwen3asr_ane.git@b7e39069e59e29745dfe97471ff0d035b276b8c6'
standard-asr pull std-qwen3asr-ane/1.7b
standard-asr status std-qwen3asr-ane/1.7b
```

导入需要 `manifest.json`、`tokenizer.json`、`embedding.npy`、`mel_filters.npy` 和 `frontend`、`encoder`、`decoder_00`、`decoder_14`、`lm_head` 五个 Core ML 模型。AirType 可导入 `.mlmodelc`，并可在本机编译 `.mlpackage`。在另一台 Mac 上交付模型时，优先提供可在目标 Mac 上编译的包。导入进度和错误显示在 Voice Input。独立缓存位于 `~/Library/Application Support/Airtype/CoreML/std-qwen3asr-ane/1.7b-lut8-b7e3906`。

## 推理契约

- 录音完成后，由现有 AirType 录音流程交付 M4A。后端解码为 16 kHz 单声道 PCM，使用 400 点周期 Hann 窗、160 样本步长、反射填充和 128-bin Whisper log-mel；短于 0.5 秒的音频补零。
- 前端以 100 帧为单位运行，编码器以 104 token 为窗口。固定聊天模板由锁定版本的分词器预先编码。中文和英文选项添加语言控制前缀，自动模式提取 `<asr_text>` 后的转写文本。
- 两个 decoder 分区各自拥有独立的 Core ML 状态。每个音频段重置状态，采用 16 token 固定图宽和 1024 token KV 缓存。解码选择全词表最高分，遇到 `151643` 或 `151645` 停止。到达容量上限时报告错误。
- 超过 30 秒的录音在接近上限的低能量位置切段，按顺序合并。后续标点、增强、审核和插入都沿用 AirType 的听写处理。
