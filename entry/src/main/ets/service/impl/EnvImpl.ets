/**
 * 环境依赖的生产实现（IClock / IIdGen / ILogger / ICrypto）。
 *
 * 为什么单独一个文件而不是散在各处：
 *   PRD §5.3 SL-5 要求"时间、随机数、日志、密钥一律可注入"。生产实现集中在这里、
 *   测试替身集中在 ohosTest/mock/，两边一目了然，不会出现"某个 impl 偷偷直接
 *   调 Date.now()"的漏网点。
 *
 * ⚠️ 全工程唯一允许直接调用 Date.now() 的地方就是下面的 SystemClock。
 *    其它任何位置都必须走 ServiceLocator.nowMs() —— 否则"保留期到期清理"
 *    「令牌过期刷新」这类逻辑将无法用固定时钟断言。
 */

import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { huks } from '@kit.UniversalKeystoreKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

import { IClock, ICrypto, IIdGen, ILogger, LogLevel } from '../contract/IEnv';
import { ErrCode, fail, sysCodeText, toAppError } from '../../model/Types';
import { scrubSecrets } from '../../common/Log';
import { BusinessError } from '@kit.BasicServicesKit';

// ─────────────────────────────────────────────────────────────
// 时钟
// ─────────────────────────────────────────────────────────────

export class SystemClock implements IClock {
  nowMs(): number {
    return Date.now();
  }
}

// ─────────────────────────────────────────────────────────────
// UTF-8 编解码
// ─────────────────────────────────────────────────────────────

/**
 * 为什么不用 @kit.ArkTS 的 buffer：
 *   `buffer.from(s, 'utf-8')` 的静态类型是 **Buffer**，而 ArkTS **不把 Buffer
 *   当作 Uint8Array 接受** —— HUKS 的 HuksParam.value / HuksOptions.inData 与
 *   cryptoFramework.DataBlob.data 都要求 Uint8Array，传 Buffer 会直接编译失败。
 *   这不是能用 as 绕过的（as 只做同族收窄，跨族要转类型）。
 *   util.TextEncoder/TextDecoder 的入参出参天然是 Uint8Array，才是正确工具。
 */
function utf8Encode(s: string): Uint8Array {
  return new util.TextEncoder().encodeInto(s);
}

function utf8Decode(b: Uint8Array): string {
  return new util.TextDecoder().decodeToString(b);
}

// ─────────────────────────────────────────────────────────────
// 随机 ID
// ─────────────────────────────────────────────────────────────

const HEX_DIGITS: string = '0123456789abcdef';

function bytesToHex(b: Uint8Array): string {
  let s = '';
  for (let i = 0; i < b.length; i++) {
    const v: number = b[i];
    s += HEX_DIGITS.charAt((v >> 4) & 0x0f);
    s += HEX_DIGITS.charAt(v & 0x0f);
  }
  return s;
}

export class CryptoIdGen implements IIdGen {
  /**
   * 惰性初始化。
   *
   * 为什么不在构造函数里创建：构造器抛错会在**装配阶段**炸掉，
   * 而那时日志服务刚装好、错误页还没渲染 —— 用户看到的是白屏。
   * 惰性化之后，构造永远成功，只有真正取随机数时才可能失败，
   * 而那时应用已经正常起来，错误能被捕获并展示。
   * 这也符合"构造函数不做可能失败的工作"这条通用原则。
   */
  private rnd: cryptoFramework.Random | null = null;

  private random(): cryptoFramework.Random {
    if (this.rnd === null) {
      this.rnd = cryptoFramework.createRandom();
    }
    return this.rnd;
  }

  private randomBytes(n: number): Uint8Array {
    const size: number = n > 0 ? n : 1;
    try {
      const blob: cryptoFramework.DataBlob = this.random().generateRandomSync(size);
      if (blob === null || blob.data === undefined || blob.data.byteLength < size) {
        throw fail(ErrCode.UNKNOWN, '安全随机数生成失败');
      }
      return blob.data;
    } catch (e) {
      throw toAppError(e, ErrCode.UNKNOWN);
    }
  }

  /**
   * 会话 ID = 128 位随机数的十六进制串（32 字符）。
   * 刻意不掺时间戳：时间戳会让 ID 在跨设备/跨时区场景下产生碰撞语义上的歧义，
   * 而 128 位随机已经足够唯一；同时也满足服务端 64 字符上限与安全字符集要求。
   */
  sessionId(): string {
    return this.hex(16);
  }

  /** RFC 4122 v4 UUID（设置 version=4、variant=10xx） */
  uuid(): string {
    const b: Uint8Array = this.randomBytes(16);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    const h: string = bytesToHex(b);
    return `${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}`;
  }

  hex(bytes: number): string {
    return bytesToHex(this.randomBytes(bytes));
  }

  u32(): number {
    const b: Uint8Array = this.randomBytes(4);
    return ((b[0] << 24) | (b[1] << 16) | (b[2] << 8) | b[3]) >>> 0;
  }
}

// ─────────────────────────────────────────────────────────────
// 日志
// ─────────────────────────────────────────────────────────────

const LOG_DOMAIN: number = 0x0D01;
const LOG_TAG: string = 'RDLink';

/** 设置项 log.level（字符串）→ 枚举；无法识别时回落到 INFO */
export function logLevelFromName(name: string): LogLevel {
  const n: string = name.trim().toLowerCase();
  if (n === 'debug' || n === 'trace') {
    return LogLevel.DEBUG;
  }
  if (n === 'warn' || n === 'warning') {
    return LogLevel.WARN;
  }
  if (n === 'error' || n === 'fatal') {
    return LogLevel.ERROR;
  }
  return LogLevel.INFO;
}

export class HilogLogger implements ILogger {
  private level: LogLevel;
  /** 日志通道自身的失败次数（仅用于诊断，不参与业务） */
  private failures: number = 0;
  private lastFailure: string = '';

  constructor(level: LogLevel = LogLevel.INFO) {
    this.level = level;
  }

  setLevel(level: LogLevel): void {
    this.level = level;
  }

  debug(msg: string, ctx?: string): void {
    this.emit(LogLevel.DEBUG, 'D', msg, ctx);
  }

  info(msg: string, ctx?: string): void {
    this.emit(LogLevel.INFO, 'I', msg, ctx);
  }

  warn(msg: string, ctx?: string): void {
    this.emit(LogLevel.WARN, 'W', msg, ctx);
  }

  error(msg: string, ctx?: string): void {
    this.emit(LogLevel.ERROR, 'E', msg, ctx);
  }

  /**
   * 落盘前统一走 scrubSecrets。
   *
   * `%{public}s` 是必须的：hilog 默认把字符串参数当隐私数据，会打印成 <private>，
   * 排查问题时等于没日志。正因为要显式公开，脱敏这道兜底更不能省。
   */
  private emit(lv: LogLevel, label: string, msg: string, ctx?: string): void {
    if (lv < this.level) {
      return;
    }
    const safeMsg: string = scrubSecrets(msg);
    const rawTag: string = ctx !== undefined && ctx.length > 0 ? ctx : '';
    const tag: string = rawTag.length > 0 ? `${LOG_TAG}/${scrubSecrets(rawTag)}` : LOG_TAG;
    const line: string = `[${label}] ${safeMsg}`;
    try {
      if (lv === LogLevel.ERROR) {
        hilog.error(LOG_DOMAIN, tag, '%{public}s', line);
      } else if (lv === LogLevel.WARN) {
        hilog.warn(LOG_DOMAIN, tag, '%{public}s', line);
      } else if (lv === LogLevel.INFO) {
        hilog.info(LOG_DOMAIN, tag, '%{public}s', line);
      } else {
        hilog.debug(LOG_DOMAIN, tag, '%{public}s', line);
      }
    } catch (e) {
      // 日志通道失败绝不能冒泡到业务：连接、上报都不该因为写不出日志而失败
      this.failures = this.failures + 1;
      this.lastFailure = toAppError(e, ErrCode.UNKNOWN).message;
    }
  }
}

// ─────────────────────────────────────────────────────────────
// 加密（令牌密文落盘）
// ─────────────────────────────────────────────────────────────

/**
 * HUKS 内的密钥别名。
 *
 * ⚠️ 该别名一经使用即固定，**改名等于丢密钥**：老密文将无法解密，
 *    用户会被迫重新登录（可接受但没必要）。故别名带版本号、不做轮换。
 */
const TOKEN_KEY_ALIAS: string = 'rdlink.token.key.v1';
/** GCM 推荐 96 位 nonce */
const GCM_NONCE_LEN: number = 12;
/** GCM AEAD 认证标签固定 128 位 */
const GCM_TAG_LEN: number = 16;

/**
 * 密钥存储级别：CE（凭据加密级，首次解锁后可访问）。
 *
 * ⚠️ 真机（Mate X5 / HarmonyOS 6）实测结论：
 *   · 不传级别 → huks_service 端 MatchHapConfig 拒绝（"need de 1"，12000011 包装）；
 *   · 显式传 DE(=0) → 同样被拒，日志一字不差 —— 服务端不接受 DE；
 *   · 官方 native 文档明确：三方应用默认存储级别 = OH_HUKS_AUTH_STORAGE_LEVEL_CE，
 *     CE 才是三方应用被服务端配置允许的级别（「need de 1」的 1 与 CE 枚举值吻合）。
 *
 * ⚠️ 级别决定密钥落盘位置（el1/el2），一经生成不可变更：
 *    gen / isKeyItemExist / init 三处参数必须一致，否则查询与会话走不同存储路径。
 */
function storageLevelProp(): huks.HuksParam {
  return {
    tag: huks.HuksTag.HUKS_TAG_AUTH_STORAGE_LEVEL,
    value: huks.HuksAuthStorageLevel.HUKS_AUTH_STORAGE_LEVEL_CE
  };
}

/**
 * HUKS 异常的系统码文案，拼进 fail 的主 message（toast 只显示 message，
 * 码必须直达用户截图）：「code=12000011 释义」；非系统异常退回 message。
 */
function sysErrText(e: Object): string {
  const be = e as BusinessError;
  if (typeof be.code === 'number' && Number.isFinite(be.code)) {
    const meaning: string | undefined = sysCodeText(be.code);
    return meaning !== undefined ? `code=${be.code} ${meaning}` : `code=${be.code}`;
  }
  return toAppError(e).message;
}

/** 提取 HUKS BusinessError 的数字错误码；非数字/无码返回 0（调用方按 0=未知处理）。 */
function huksErrCode(e: Object): number {
  const be = e as BusinessError;
  return typeof be.code === 'number' && Number.isFinite(be.code) ? be.code : 0;
}

export class HuksCrypto implements ICrypto {  /** 同上：字段初始化式也可能抛，故一律惰性化 */
  private b64: util.Base64Helper | null = null;
  private rnd: cryptoFramework.Random | null = null;
  private keyReady: boolean = false;

  private base64(): util.Base64Helper {
    if (this.b64 === null) {
      this.b64 = new util.Base64Helper();
    }
    return this.b64;
  }

  private random(): cryptoFramework.Random {
    if (this.rnd === null) {
      this.rnd = cryptoFramework.createRandom();
    }
    return this.rnd;
  }

  private randomBytes(n: number): Uint8Array {
    const blob: cryptoFramework.DataBlob = this.random().generateRandomSync(n);
    if (blob === null || blob.data === undefined) {
      throw fail(ErrCode.UNKNOWN, '安全随机数生成失败');
    }
    return blob.data;
  }

  /**
   * 确保 HUKS 中存在 AES-256-GCM 主密钥。
   *
   * 为什么用 HUKS 而不是"把密钥存在 Preferences 里"：
   *   存在 Preferences 里的密钥与它保护的密文躺在同一个文件里，等于把钥匙挂在锁上 ——
   *   一旦拿到应用沙箱目录（root / 备份导出 / 调试镜像）即可同时取得两者。
   *   HUKS 的密钥由 TEE 保护且**不可导出**，密文离开本机也解不开。
   */
  private async ensureKey(): Promise<void> {
    if (this.keyReady) {
      return;
    }
    const props: huks.HuksParam[] = [
      { tag: huks.HuksTag.HUKS_TAG_ALGORITHM, value: huks.HuksKeyAlg.HUKS_ALG_AES },
      { tag: huks.HuksTag.HUKS_TAG_KEY_SIZE, value: huks.HuksKeySize.HUKS_AES_KEY_SIZE_256 },
      {
        tag: huks.HuksTag.HUKS_TAG_PURPOSE,
        value: huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_ENCRYPT | huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_DECRYPT
      },
      { tag: huks.HuksTag.HUKS_TAG_PADDING, value: huks.HuksKeyPadding.HUKS_PADDING_NONE },
      { tag: huks.HuksTag.HUKS_TAG_BLOCK_MODE, value: huks.HuksCipherMode.HUKS_MODE_GCM },
      { tag: huks.HuksTag.HUKS_TAG_DIGEST, value: huks.HuksKeyDigest.HUKS_DIGEST_NONE },
      storageLevelProp()
    ];
    const opts: huks.HuksOptions = { properties: props };
    try {
      let exist: boolean = false;
      try {
        exist = await huks.isKeyItemExist(TOKEN_KEY_ALIAS, opts);
      } catch (e) {
        // ⚠️ 真机行为（Mate X5 实测）：密钥不存在时 isKeyItemExist 抛 12000011
        // （Queried entity does not exist）而不是返回 false —— 必须接住并按"不存在"处理，
        // 否则首次登录永远报「密钥库不可用」。其它异常（参数/通信失败）继续上抛。
        if (huksErrCode(e) === 12000011) {
          exist = false;
        } else {
          // arkts-limited-throw：不能重抛 catch 的任意类型变量，转 AppError 保留信息
          throw toAppError(e, ErrCode.STORAGE);
        }
      }
      if (!exist) {
        await huks.generateKeyItem(TOKEN_KEY_ALIAS, opts);
      }
    } catch (e) {
      throw fail(ErrCode.STORAGE, `密钥库不可用，无法保护登录令牌 [${sysErrText(e)}]`,
        toAppError(e).message);
    }
    this.keyReady = true;
  }

  /**
   * 构造单次调用参数（genProperties 之外的公用部分）。
   *
   * ⚠️ GCM 解密必须传 aeadTag（HUKS_TAG_AE_TAG 单独下发，inData 只送纯密文）——
   *    这是官方文档明确要求的解密参数形态（ ArkTS 示例：
   *    inData = cipherData.slice(0, cipherData.length - 16) ）。
   *    把 tag 拼进 inData 会让 TEE 在 Init 阶段直接拒绝
   *    （Mate X5 / HarmonyOS 6 实测：libteec invoke cmd failed，ret=-30 → NAPI 包装为 401）。
   *    加密路径不涉及 aeadTag —— tag 由 HUKS 算出后经 finishSession 返回的
   *    res.properties（HUKS_TAG_AE_TAG）带回，须由调用方取出自行拼入密文布局。
   */
  private cipherProps(purpose: number, nonce: Uint8Array, aad: string, aeadTag?: Uint8Array,
    nonceAsTag: boolean = false): huks.HuksParam[] {
    const props: huks.HuksParam[] = [];
    props.push({ tag: huks.HuksTag.HUKS_TAG_ALGORITHM, value: huks.HuksKeyAlg.HUKS_ALG_AES });
    props.push({ tag: huks.HuksTag.HUKS_TAG_KEY_SIZE, value: huks.HuksKeySize.HUKS_AES_KEY_SIZE_256 });
    props.push({ tag: huks.HuksTag.HUKS_TAG_PURPOSE, value: purpose });
    props.push({ tag: huks.HuksTag.HUKS_TAG_PADDING, value: huks.HuksKeyPadding.HUKS_PADDING_NONE });
    props.push({ tag: huks.HuksTag.HUKS_TAG_BLOCK_MODE, value: huks.HuksCipherMode.HUKS_MODE_GCM });
    props.push({ tag: huks.HuksTag.HUKS_TAG_DIGEST, value: huks.HuksKeyDigest.HUKS_DIGEST_NONE });
    // GCM 的 nonce：常规走 HUKS_TAG_IV（加密路径真机实测可用）；
    // nonceAsTag=true 走 HUKS_TAG_NONCE —— 仅用于布局自证矩阵（0.4.60），
    // 真机 TEE 行为与官方文档不符时两口都要试。
    props.push({ tag: nonceAsTag ? huks.HuksTag.HUKS_TAG_NONCE : huks.HuksTag.HUKS_TAG_IV, value: nonce });
    // 会话级别必须与生成密钥时的存储级别一致（否则 init 定位到另一处存储路径）
    props.push(storageLevelProp());
    if (aad.length > 0) {
      props.push({ tag: huks.HuksTag.HUKS_TAG_ASSOCIATED_DATA, value: utf8Encode(aad) });
    }
    if (aeadTag !== undefined) {
      props.push({ tag: huks.HuksTag.HUKS_TAG_AE_TAG, value: aeadTag });
    }
    return props;
  }

  /**
   * 输出 base64(nonce || ciphertext || tag)，与服务端与 PC 端的约定一致。
   *
   * ⚠️ HUKS **没有** one-shot 的 encryptData / decryptData（那是早期接口，
   *    现行 SDK 的 @ohos.security.huks 已不再导出它们，调了直接编译失败）。
   *    统一走三段式会话：
   *      initSession（下发 purpose / IV / AAD 等参数）→ finishSession（送数据、取结果）
   *    单段短数据无需 updateSession，直接 finish 即完成一次加解密。
   */
  async encryptGcm(plain: string, aad: string): Promise<string> {
    await this.ensureKey();
    const nonce: Uint8Array = this.randomBytes(GCM_NONCE_LEN);
    const plainBytes: Uint8Array = utf8Encode(plain);
    const initOpts: huks.HuksOptions = {
      properties: this.cipherProps(huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_ENCRYPT, nonce, aad)
    };
    let out: Uint8Array | undefined = undefined;
    let tag: Uint8Array | undefined = undefined;
    try {
      const session: huks.HuksSessionHandle = await huks.initSession(TOKEN_KEY_ALIAS, initOpts);
      // ⚠️ 官方示例：加密的 finishSession **同样传与 init 同一组属性**
      //    （0.4.57 在此传空 properties ⇒ res.properties 不带 AE_TAG，
      //    「未取得密文或 AE tag」防御错误真机实锤，0.4.58 修正）。
      const finOpts: huks.HuksOptions = { properties: initOpts.properties, inData: plainBytes };
      const res: huks.HuksReturnResult = await huks.finishSession(session.handle, finOpts);
      out = res.outData;
      // 🔴 GCM 加密的 tag 在返回的 properties（HUKS_TAG_AE_TAG）里
      //    （官方 ArkTS 示例：getParam(result.properties, HUKS_TAG_AE_TAG)）。
      //    0.4.56 及之前直接把 outData 当「密文||tag」存盘 ⇒ blob 尾 16 字节其实是密文，
      //    解密取「tag」必然校验失败（TEE Finish ret=-3，Mate X5 实锤）。
      const props: huks.HuksParam[] = res.properties ?? [];
      const tagParam: huks.HuksParam | undefined =
        props.find((p: huks.HuksParam) => p.tag === huks.HuksTag.HUKS_TAG_AE_TAG);
      tag = tagParam === undefined ? undefined : (tagParam.value as Uint8Array);
      if (tag === undefined) {
        // 诊断：取不到 AE_TAG 时把返回属性表与长度打出来（只打 tag id 与长度，不打值防泄露）
        const tagIds: string =
          props.map((p: huks.HuksParam) => `0x${(p.tag as number).toString(16)}`).join(',');
        hilog.info(0x0D01, 'RDLink/env',
          '[gcm] plain=%{public}d out=%{public}d props=%{public}d tags=[%{public}s]',
          plainBytes.length, out === undefined || out === null ? -1 : out.length,
          props.length, tagIds);
      }
    } catch (e) {
      throw fail(ErrCode.STORAGE, `令牌加密失败 [${sysErrText(e)}]`, toAppError(e).message);
    }
    if (out === undefined || out === null) {
      throw fail(ErrCode.STORAGE, '令牌加密失败：未取得密文');
    }
    // 🔴 真机形态定案（0.4.59，[gcm] 诊断日志实锤）：
    //    out = 明文 + 28 = 12(IV) + 16(tag) —— 这台设备的 TEE 把 IV 与 tag
    //    **都嵌在 outData 里**返回，res.properties 恒空（与官方文档「tag 在
    //    properties」不符）。此前所有版本存盘 = 我们的nonce ‖ outData，
    //    解密无论怎么切都混着 TEE 自己的 nonce ⇒ 永远对不上。
    //    修法 = 布局自证：加密后立刻用真实解密会话逐一验证候选布局，
    //    胜者归一化为 nonce||ct||tag 存盘 ⇒ 解密端零改动，
    //    且「加密成功 ⇒ 必可解密」由自证保证（自证失败则拒绝存盘）。
    if (tag !== undefined) {
      // 标准形态（官方文档）：out=纯密文，tag 在返回属性里
      const joined: Uint8Array = new Uint8Array(nonce.length + (out as Uint8Array).length + tag.length);
      joined.set(nonce, 0);
      joined.set(out as Uint8Array, nonce.length);
      joined.set(tag, nonce.length + (out as Uint8Array).length);
      return this.base64().encodeToStringSync(joined);
    }
    const o: Uint8Array = out as Uint8Array;
    const tail16: Uint8Array = o.slice(o.length - GCM_TAG_LEN);
    // 候选布局（[名称, nonce, ct, tag]）；0.4.60 起含「TEE 把 IV 拼进明文再加密」形态
    const layouts: Array<[string, Uint8Array, Uint8Array, Uint8Array]> = [
      ['iv||ct||tag', o.slice(0, GCM_NONCE_LEN),
        o.slice(GCM_NONCE_LEN, o.length - GCM_TAG_LEN), tail16],
      ['ct||iv||tag', o.slice(o.length - GCM_TAG_LEN - GCM_NONCE_LEN, o.length - GCM_TAG_LEN),
        o.slice(0, o.length - GCM_TAG_LEN - GCM_NONCE_LEN), tail16],
      ['ct||tag||iv', o.slice(o.length - GCM_NONCE_LEN),
        o.slice(0, o.length - GCM_NONCE_LEN - GCM_TAG_LEN), o.slice(o.length - GCM_NONCE_LEN - GCM_TAG_LEN, o.length - GCM_NONCE_LEN)],
      ['tag||iv||ct', o.slice(GCM_TAG_LEN, GCM_TAG_LEN + GCM_NONCE_LEN),
        o.slice(GCM_TAG_LEN + GCM_NONCE_LEN), o.slice(0, GCM_TAG_LEN)]
    ];
    // nonce 传法两种都要试：IV 与 NONCE 在真机 TEE 上未必等价
    const nonceVariants: Array<[string, boolean]> = [['IV', false], ['NONCE', true]];
    for (const c of layouts) {
      const cName: string = c[0];
      const cNonce: Uint8Array = c[1];
      const cBody: Uint8Array = c[2];
      const cTag: Uint8Array = c[3];
      if (cBody.length <= 0) {
        continue;
      }
      for (const nv of nonceVariants) {
        const nvName: string = nv[0];
        const nvAsTag: boolean = nv[1];
        try {
          const dp: huks.HuksParam[] =
            this.cipherProps(huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_DECRYPT, cNonce, aad, cTag, nvAsTag);
          const s2: huks.HuksSessionHandle =
            await huks.initSession(TOKEN_KEY_ALIAS, { properties: dp });
          await huks.finishSession(s2.handle, { properties: dp, inData: cBody });
          hilog.info(0x0D01, 'RDLink/env',
            '[gcm] 布局自证通过: %{public}s / nonce=%{public}s (out=%{public}d)',
            cName, nvName, o.length);
          const joined: Uint8Array =
            new Uint8Array(cNonce.length + cBody.length + cTag.length);
          joined.set(cNonce, 0);
          joined.set(cBody, cNonce.length);
          joined.set(cTag, cNonce.length + cBody.length);
          return this.base64().encodeToStringSync(joined);
        } catch (e2) {
          // 候选失败属预期，但必须留痕：Init 拒（参数形态）与 Finish 拒（tag 不匹配）要能区分
          hilog.warn(0x0D01, 'RDLink/env',
            '[gcm] 自证候选失败: %{public}s',
            `${cName} / nonce=${nvName} [${sysErrText(e2)}]`);
        }
      }
    }
    hilog.error(0x0D01, 'RDLink/env',
      '[gcm] 布局自证全部失败: out=%{public}d plain=%{public}d',
      o.length, plainBytes.length);
    throw fail(ErrCode.STORAGE, '令牌加密失败：密文布局自证未通过');
  }

  /**
   * 解密失败一律归为 UNAUTHORIZED。
   *
   * 理由：失败只有三种成因 —— 密文被截断/篡改、AAD 变了、HUKS 主密钥丢了
   * （重装应用、清数据）。三者都只能靠"清空令牌重新登录"恢复，
   * 与网络/存储故障的处理方式完全不同，因此必须给出可区分的错误码。
   *
   * ⚠️ 密文布局 base64(nonce || ciphertext || tag)，解密前必须三段拆开：
   *    tag 经 HUKS_TAG_AE_TAG 属性下发，inData 只送纯密文（nonce 与 tag 都不进 inData）。
   *    tag 拼在 inData 里会在 TEE Init 阶段被直接拒绝（Mate X5 实测 ret=-30 → 401）。
   *
   * ⚠️ 第二层（0.4.55 真机迭代 2）：Init 过了还不够 —— Finish 也要带同一组属性。
   *    GCM 的 tag 校验发生在 Finish；Finish 只传 properties:[] 时 TEE 拿不到
   *    NONCE/AE_TAG/AAD，HuksAccessFinish ret=-3（Mate X5 实测）。官方 ArkTS
   *    示例就是把同一个 options（含全部属性）同时传给 initSession 与 finishSession。
   *
   * ⚠️ 第三层（0.4.57 真机迭代 3）：tag 必须是**真的** —— 加密侧的 tag 来自
   *    finishSession 返回的 res.properties（HUKS_TAG_AE_TAG），outData 只是纯密文；
   *    0.4.56 及之前把 outData 当「密文||tag」整段存盘 ⇒ 解密取到的「tag」是密文
   *    尾巴，Finish 恒 ret=-3（0.4.55/0.4.56 两版失败日志同位同值即证据：
   *    与 Finish 带不带属性无关，是 tag 本身对不上）。
   */
  async decryptGcm(enc: string, aad: string): Promise<string> {
    await this.ensureKey();
    let all: Uint8Array;
    try {
      all = this.base64().decodeSync(enc);
    } catch (e) {
      throw fail(ErrCode.UNAUTHORIZED, '令牌密文格式损坏，需要重新登录', toAppError(e).message);
    }
    // nonce(12) + 至少 1 字节密文 + tag(16)
    if (all.length <= GCM_NONCE_LEN + GCM_TAG_LEN) {
      throw fail(ErrCode.UNAUTHORIZED, '令牌密文长度异常，需要重新登录');
    }
    const nonce: Uint8Array = all.slice(0, GCM_NONCE_LEN);
    const tag: Uint8Array = all.slice(all.length - GCM_TAG_LEN);
    const body: Uint8Array = all.slice(GCM_NONCE_LEN, all.length - GCM_TAG_LEN);
    // 🔴 真机定案（0.4.60 全矩阵自证实锤 06:23）：解密 nonce 必须走
    //    HUKS_TAG_NONCE —— 同一段密文同一把钥匙，IV 传法全部 401，
    //    NONCE 传法通过（ct||tag||iv 布局）。0.4.55 用 NONCE 失败只是
    //    因为当时 tag 是假的；0.4.58 改回 IV 属于错误收回，此处纠正。
    const props: huks.HuksParam[] =
      this.cipherProps(huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_DECRYPT, nonce, aad, tag, true);
    let out: Uint8Array | undefined = undefined;
    try {
      const session: huks.HuksSessionHandle =
        await huks.initSession(TOKEN_KEY_ALIAS, { properties: props });
      const res: huks.HuksReturnResult =
        await huks.finishSession(session.handle, { properties: props, inData: body });
      out = res.outData;
    } catch (e) {
      throw fail(ErrCode.UNAUTHORIZED, `令牌解密失败，需要重新登录 [${sysErrText(e)}]`,
        toAppError(e).message);
    }
    if (out === undefined || out === null) {
      throw fail(ErrCode.UNAUTHORIZED, '令牌解密失败，需要重新登录');
    }
    return utf8Decode(out);
  }

  async sha256Hex(input: string): Promise<string> {
    try {
      const md: cryptoFramework.Md = cryptoFramework.createMd('SHA256');
      await md.update({ data: utf8Encode(input) });
      const digest: cryptoFramework.DataBlob = await md.digest();
      return bytesToHex(digest.data);
    } catch (e) {
      throw toAppError(e, ErrCode.UNKNOWN);
    }
  }

  async newSalt(): Promise<string> {
    return bytesToHex(this.randomBytes(16));
  }
}

/**
 * 密钥库不可用时的降级实现。
 *
 * 为什么需要它：HuksCrypto 的**构造期**就会创建 Random 实例，若加密框架异常，
 * 构造会抛错。此时有两种选择 ——
 *   ① 让 Bootstrap 失败 → 整个应用起不来，用户连"看设置、看留痕"都做不到；
 *   ② 装一个只会报错的替身 → 应用可用，只有"要保存/解密令牌"这一步明确失败。
 * 选 ②。理由与本项目其它降级路径一致：**局部能力缺失不应升级为整体不可用**
 * （FR-11-5 的降级思想同样适用）。用户会看到一句明确的原因，而不是启动即崩。
 *
 * 四个方法全部抛错而不是返回假值 —— 假值会让"令牌看起来保存成功、
 * 重启后登录态消失"，比直接报错难排查得多。
 */
export class UnavailableCrypto implements ICrypto {
  private readonly reason: string;

  constructor(reason: string) {
    this.reason = reason;
  }

  async encryptGcm(plain: string, aad: string): Promise<string> {
    throw fail(ErrCode.STORAGE, '设备密钥库不可用，无法保存登录令牌', this.reason);
  }

  async decryptGcm(enc: string, aad: string): Promise<string> {
    throw fail(ErrCode.UNAUTHORIZED, '设备密钥库不可用，登录状态无法恢复', this.reason);
  }

  async sha256Hex(input: string): Promise<string> {
    throw fail(ErrCode.STORAGE, '设备密钥库不可用，无法计算摘要', this.reason);
  }

  async newSalt(): Promise<string> {
    throw fail(ErrCode.STORAGE, '设备密钥库不可用，无法生成随机盐', this.reason);
  }
}
