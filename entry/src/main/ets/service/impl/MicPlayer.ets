/**
 * MicPlayer —— 麦克风采集器（0.4.37 双向语音：手机麦克风 → 电脑喇叭）。
 *
 * 数据流：AudioCapturer(S16LE 48k mono)
 *   --read--> Int16→Float32 归一化 --micPush--> 核心攒 20ms(960样本)
 *   → opus 编码 → Message{AudioFrame} → 会话通道 → 对端播放
 *
 * 为什么采集 S16LE 而不是 F32LE：S16 是 AudioCapturer 全平台保证支持的
 * 格式，F32 支持随系统版本浮动；Int16→f32 归一化是 960 样本/20ms 的
 * 一次线性除法，开销可忽略。
 *
 * 泵节奏：SessionServiceImpl 每 MIC_POLL_MS(20ms) 调一次 pump()。
 * 核心侧攒帧（不足 960 留缓冲），所以 ArkTS 侧读到多少喂多少，帧长
 * 与 read 返回量解耦。
 *
 * 回声（第一版已知限制）：手机外放 + 麦克风同开 ⇒ 对端听到自己的回声，
 * 建议耳机使用。
 *
 * 生命周期：用户在会话内开麦克风时 ensureStarted（首次需麦克风权限，
 * 授权在 SessionPage 层做），关/断开时 stop。
 */

import audio from '@ohos.multimedia.audio';

/** 采集格式：48kHz 单声道 S16LE（与核心 MIC_SAMPLE_RATE/MIC_CHANNELS 对齐） */
const MIC_RATE: audio.AudioSamplingRate = audio.AudioSamplingRate.SAMPLE_RATE_48000;

export class MicPlayer {
  private capturer: audio.AudioCapturer | null = null;
  /** 每次读取字节数（getBufferSize 实测值；read 的 size 单位是字节） */
  private frameBytes: number = 1920;
  /** 归一化输出缓冲（按最大帧给满：1920B/2=960 样本；帧再大就截断喂） */
  private f32: Float32Array = new Float32Array(960);
  /** 喂样本函数（注入 CoreBridge.micPush），避免本类反向依赖桥实现 */
  private push: ((samples: Float32Array) => number) | null = null;
  // ── RMS 电平观测（0.4.47）──
  // 语音正常电平约 -30~-15 dBFS；持续 < -40 dBFS = 采集链路把声音压小了
  // （NS/AGC 嫌疑），持续接近 0dB 方波感 = 削波。每 2s 记一条。
  private rmsAcc: number = 0;
  private rmsN: number = 0;
  private lastRmsLogMs: number = 0;
  /**
   * 0.4.46 防重入闸门：上一跳的阻塞 read 还在 await 未返回时，定时器下一跳
   * 直接跳过。为什么必须有：pump() 是 async，await 让出 JS 事件循环后
   * setInterval(20ms) 的下一跳照样进来 —— 无防护时会有多个并发 read 同时
   * 打到同一个 AudioCapturer，OHOS 对并发 read 无顺序保证，返回数据可能
   * 重叠/交错 → 样本重复/乱序 → 周期性毛刺（听感「哒哒哒」）。
   * 0.4.43/0.4.45 两版怎么改泵策略都无效，正因重入一直存在。
   */
  private pumping: boolean = false;
  /** 0.4.49-diag2：前 10 次 read 打印返回字节数（判定 read 是否超量返回） */
  private readProbeLeft: number = 10;

  /** 确保采集器运行（幂等）。已运行直接返回。 */
  async ensureStarted(push: (samples: Float32Array) => number): Promise<void> {
    this.push = push;
    if (this.capturer !== null) {
      return;
    }
    const opts: audio.AudioCapturerOptions = {
      streamInfo: {
        samplingRate: MIC_RATE,
        channels: audio.AudioChannel.CHANNEL_1,
        sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
        encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW,
      },
      capturerInfo: {
        // 0.4.47：回退 SOURCE_TYPE_MIC（0.4.38 曾改 VOICE_COMMUNICATION）。
        // 判定依据：①「闷」横跨两套 opus 参数（0.4.38 VOIP/64k 报闷 →
        // 0.4.44 AUDIO/96k 仍闷）⇒ 源头在采集链路不在编码；②VOICE_COMMUNICATION
        // 的 AEC 参考信号 = 手机本机播放的音频，而手机端从不播放远程声音，
        // AEC 零收益；代价却是系统 NS/AGC 把语音压小压闷（实测「小、闷、
        // 听不清内容」）⇒ 白付代价，退回原始麦克风。回声的真正解法：
        // 戴耳机 / 调低电脑喇叭音量（对端物理回声，采集端 AEC 管不了）。
        source: audio.SourceType.SOURCE_TYPE_MIC,
        capturerFlags: 0,
      },
    };
    const c = await audio.createAudioCapturer(opts);
    try {
      await c.start();
    } catch (e) {
      // start 失败必须释放，否则麦克风被占死，下次开启永远失败
      try {
        await c.release();
      } catch (e2) {
        // 已释放/系统回收，忽略
      }
      throw e as Error;
    }
    this.capturer = c;
    try {
      // SDK d.ts 实锤：AudioCapturer 没有 getFrameSize，只有 getBufferSize（字节）。
      // 它就是单次 read 的推荐长度（48k mono S16LE 下典型 1920B=20ms，实测可能更大）。
      const fs: number = await c.getBufferSize();
      if (fs > 0) {
        this.frameBytes = fs;
        console.info(`[RDLink/MicPlayer] 采集缓冲 ${fs}B（${(fs / 2).toFixed(0)} 样本/次）`);
      }
    } catch (e) {
      // 取不到缓冲长度就用默认 1920（20ms@48k mono S16LE），兼容系统实现差异
    }
  }

  /**
   * 泵一跳：阻塞读一拍 → 归一化 → 喂核心。未初始化时静默返回。
   *
   * 0.4.45：**回退 0.4.43 的"非阻塞排空积压"**。实测开麦即"哒哒哒"噪音，
   * 且 188 播放侧 0 条 skip（不缺数据）—— 排空循环的非阻塞 read 涉嫌返回
   * 尾部无效数据的缓冲（OHOS 实现差异），把垃圾样本喂进编码链。回到
   * 0.4.38 验证过的纯阻塞读：宁可等一拍也不制造断流，读多少喂多少。
   */
  async pump(): Promise<void> {
    const c = this.capturer;
    const push = this.push;
    if (c === null || push === null) {
      return;
    }
    // 0.4.46：上一跳 read 未返回时跳过本跳（宁可 20ms 静默也不并发读）
    if (this.pumping) {
      return;
    }
    this.pumping = true;
    try {
      let buf: ArrayBuffer;
      try {
        // 阻塞读（isBlocking=true）：宁可等一拍也不制造断流
        buf = await c.read(this.frameBytes, true);
      } catch (e) {
        // 读失败（设备被抢/状态漂移）：本跳放弃，下一跳重试
        return;
      }
      if (!buf || buf.byteLength < 2) {
        return;
      }
      if (this.readProbeLeft > 0) {
        this.readProbeLeft -= 1;
        console.info(`[RDLink/MicPlayer] [read-probe] 请求=${this.frameBytes}B 实收=${buf.byteLength}B（${(buf.byteLength / 2).toFixed(0)} 样本）`);
      }
      this.feed(buf);
    } finally {
      this.pumping = false;
    }
  }

  /**
   * Int16LE → f32 归一化并按 960 样本分块喂核心。
   * 0.4.38 修"哒哒"周期性杂音：核心侧 mic_push 按任意长度攒帧，读多少喂多少，
   * 按 960 样本分块循环喂，一块不丢。
   */
  private feed(buf: ArrayBuffer): void {
    const push = this.push;
    if (push === null) {
      return;
    }
    const view = new Int16Array(buf);
    const total = view.length;
    let off = 0;
    while (off < total) {
      const cnt: number = Math.min(960, total - off);
      for (let i = 0; i < cnt; i++) {
        const s = view[off + i] / 32768.0;
        this.f32[i] = s;
        // RMS 观测：累计平方和（0.4.47）
        this.rmsAcc += s * s;
        this.rmsN += 1;
      }
      push(this.f32.subarray(0, cnt));
      off += cnt;
    }
    // 每 2s 打一条电平：20*log10(sqrt(mean(x^2)) + 1e-9) dBFS
    const now = Date.now();
    if (this.rmsN > 0 && now - this.lastRmsLogMs >= 2000) {
      const rms = Math.sqrt(this.rmsAcc / this.rmsN);
      const dbfs = 20 * Math.log10(rms + 1e-9);
      console.info(`[RDLink/MicPlayer] 采集电平 ${dbfs.toFixed(1)} dBFS（rms=${rms.toFixed(4)}，${this.rmsN} 样本）`);
      this.rmsAcc = 0;
      this.rmsN = 0;
      this.lastRmsLogMs = now;
    }
  }

  /** 停止并释放采集器（幂等）。关麦克风/断会话时调用。 */
  async stop(): Promise<void> {
    const c = this.capturer;
    this.capturer = null;
    this.push = null;
    if (c !== null) {
      try {
        await c.stop();
      } catch (e) {
        // stop 失败也要继续 release —— 半死状态比重复异常更糟
      }
      try {
        await c.release();
      } catch (e) {
        // 已释放/系统回收，忽略
      }
    }
  }
}
