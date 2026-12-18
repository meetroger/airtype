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

- 录音完成后，现有 AirType 流程继续归档 M4A。ANE 读取原始 WAV 并转换为 16 kHz 单声道 PCM，使用 400 点周期 Hann 窗、160 样本步长、反射填充和 128-bin Whisper log-mel；短于 0.5 秒的音频补零。
- 前端以 100 帧为单位运行，编码器以 104 token 为窗口。固定聊天模板由锁定版本的分词器预先编码。中文和英文选项添加语言控制前缀，自动模式提取 `<asr_text>` 后的转写文本。
- 两个 decoder 分区各自拥有独立的 Core ML 状态。每个音频段重置状态，采用 16 token 固定图宽和 1024 token KV 缓存。解码选择全词表最高分，遇到 `151643` 或 `151645` 停止。到达容量上限时报告错误。
- 超过 30 秒的录音在接近上限的低能量位置切段，按顺序合并。后续标点、增强、审核和插入都沿用 AirType 的听写处理。

## 录音中的提前编码

录音期间在后台准备模型。探测到约 0.5 秒低音量时，尝试提前编码第一段模型输入的前缀。停顿只影响调度。完成录音后，仍按原来的模型分段和顺序生成转写。录音仍归档为 M4A，ANE 从同一次录音的原始 WAV 转写，确保它和后台前缀使用相同的 PCM。

前端缓存只复用归一化后完全相等的完整特征块。编码器缓存只复用输入完全相等的窗口。如果后续音量、窗口末尾或长录音切点改变了输入，按最终 PCM 重新计算。缓存仅在同一次听写内有效。日志分别记录音频编码、文字解码、缓存命中和停录到原始转写的时间。

## 实时草稿

ANE 后端默认开启 **Live transcription preview**，可以在 Voice Input 关闭。录音中检测到约 0.5 秒低音量后，在悬浮窗显示一版临时草稿。长录音的草稿关注最近约 30 秒，原有首段编码缓存和录音文件继续用于最终识别。停录时取消正在运行的草稿解码，保留已显示的文字，最终结果生成后由原有审核或插入流程交付。草稿和最终识别都使用 Core ML CPU + Neural Engine。


## 提前确认段落

**Confirm segments while recording** 默认开启。0.5 秒停顿可触发草稿。持续约 1.2 秒的低音量、至少 2 秒的待确认语音，以及补听部分静音后两次识别结果一致，才确认段落。悬浮窗分别显示已确认文字和临时草稿。这是应用的复用规则。

每次确认记录原始 PCM 的结束位置。停录后，AirType 沿用已确认的连续前缀，从它的 PCM 结束位置识别剩余音频。存在分歧的停顿仍留在待识别音频里，可在后续停顿中重新确认。连续较长、无法确认边界时，停录后的分段识别覆盖整个未确认区域。关闭此开关可使用停录后整段解码。已确认文字与尾段一起交给现有的标点、LLM 整理和结果交付流程。
