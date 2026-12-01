/**
 * AudioPlayer —— 远端声音播放器（0.4.35 单向听声）。
 *
 * 数据流：核心 PCM 队列（audio.rs，cap 300ms）
 *   --rdlink_audio_pop--> AudioPlayer --write--> AudioRenderer(f32le)
 *
 * 泵节奏：SessionServiceImpl 每 AUDIO_POLL_MS(30ms) 调一次 pump()，一次把
 * 核心队列里现有样本全部取走写入渲染器 —— 渲染器内部缓冲负责吸收 JS 定时器
 * 的抖动；核心侧 300ms 上限兜底（泵停摆就丢最旧，保实时）。
 *
 * ⚠️ SDK d.ts 实锤：AudioRenderer.write 只收 **ArrayBuffer**（没有 Float32Array
 *    重载），所以这里经 `buffer.slice` 拷出有效段 —— 30ms 一次、几 KB，开销可忽略。
 *
 * 生命周期：每次会话连接时 ensureStarted（格式未知则由泵第一跳查 audioInfo
 * 再建），断开/关声音时 stop。格式变化（理论上单会话内不变）会触发重建。
 */

import audio from '@ohos.multimedia.audio';

/** 单次 pop 的容量上限（样本数）＝ 1s@48kHz；核心队列上限 300ms，正常永远够 */
const POP_CAP_SAMPLES = 48000;

export class AudioPlayer {
  private renderer: audio.AudioRenderer | null = null;
  /** 渲染器当前格式指纹（"48000x1"）；格式变化 ⇒ 整个重建 */
  private fmtKey: string = '';
  private out: Float32Array = new Float32Array(POP_CAP_SAMPLES);
  /** 取样本函数（注入 CoreBridge.audioPop），避免本类反向依赖桥实现 */
  private pop: ((out: Float32Array) => number) | null = null;

  /**
   * 确保渲染器按给定格式运行。格式变化时重建；已运行则幂等。
   * @param sampleRate 采样率（核心 audioInfo 的 sampleRate，opus 合法值）
   * @param channels   声道数 1/2
   * @param pop        取样本函数
   */
  async ensureStarted(sampleRate: number, channels: number,
    pop: (out: Float32Array) => number): Promise<void> {
    const key = `${sampleRate}x${channels}`;
    if (this.renderer !== null && this.fmtKey !== key) {
      await this.stop();
    }
    this.pop = pop;
    if (this.renderer === null) {
      const opts: audio.AudioRendererOptions = {
        streamInfo: {
          samplingRate: AudioPlayer.mapRate(sampleRate),
          channels: channels === 2 ? audio.AudioChannel.CHANNEL_2 : audio.AudioChannel.CHANNEL_1,
          sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_F32LE,
          encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW,
        },
        rendererInfo: {
          // 0.4.38：STREAM_USAGE_MUSIC → STREAM_USAGE_VOICE_COMMUNICATION。
          // 双向语音的回声消除（AEC）需要系统知道"参考信号"= 本机正在播放的声音，
          // 采集侧（MicPlayer）SOURCE_TYPE_VOICE_COMMUNICATION + 播放侧本 usage
          // 成对出现系统才挂 AEC 链路。副作用：下行音量归通话音量体系（音量键），
          // App 内音量滑条不受影响。
          usage: audio.StreamUsage.STREAM_USAGE_VOICE_COMMUNICATION,
          rendererFlags: 0,
        },
      };
      this.renderer = await audio.createAudioRenderer(opts);
      this.fmtKey = key;
      await this.renderer.start();
    }
  }

  /**
   * 泵一跳：把核心队列现有样本全部取走写入渲染器。
   * 未初始化（格式未知）或取不到样本时静默返回 —— 调用方无需判断状态。
   */
  async pump(): Promise<void> {
    const r = this.renderer;
    const pop = this.pop;
    if (r === null || pop === null) {
      return;
    }
    const n = pop(this.out);
    if (n <= 0) {
      return;
    }
    // Float32Array → ArrayBuffer（write 的唯一重载）；slice 拷贝有效段
    const bytes: ArrayBuffer = this.out.buffer.slice(0, n * 4);
    await r.write(bytes);
  }

  /** 音量 0.0~1.0（超界钳制）。未初始化时只记住意图 ⇒ 不，音量随 renderer 走。 */
  async setVolume(v: number): Promise<void> {
    const clamped = Math.min(1.0, Math.max(0.0, v));
    if (this.renderer !== null) {
      await this.renderer.setVolume(clamped);
    }
  }

  /** 停止并释放渲染器（幂等）。关声音/断会话时调用。 */
  async stop(): Promise<void> {
    const r = this.renderer;
    this.renderer = null;
    this.fmtKey = '';
    this.pop = null;
    if (r !== null) {
      try {
        await r.stop();
      } catch (e) {
        // stop 失败也要继续 release —— 渲染器半死状态比重复异常更糟
      }
      try {
        await r.release();
      } catch (e) {
        // 已释放/系统回收，忽略
      }
    }
  }

  /** 采样率数值 → SDK 枚举（opus 合法值全集；未知值回退 48k） */
  private static mapRate(rate: number): audio.AudioSamplingRate {
    switch (rate) {
      case 8000:
        return audio.AudioSamplingRate.SAMPLE_RATE_8000;
      case 12000:
        return audio.AudioSamplingRate.SAMPLE_RATE_12000;
      case 16000:
        return audio.AudioSamplingRate.SAMPLE_RATE_16000;
      case 24000:
        return audio.AudioSamplingRate.SAMPLE_RATE_24000;
      default:
        return audio.AudioSamplingRate.SAMPLE_RATE_48000;
    }
  }
}
