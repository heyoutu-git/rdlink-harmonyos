/**
 * Preferences 后端实现（@ohos.data.preferences）。
 *
 * 这是 IPrefBackend 的生产实现，由 Bootstrap 注入 StoreServiceImpl。
 * 抽出来的唯一目的是让 StoreServiceImpl 可以脱离 Context 被单测覆盖
 * （Preferences 必须拿 Context 才能打开）。
 *
 * ⚠️ 敏感项说明：
 *    `account.token_enc` 在此是**密文**（由 ICrypto 加密后写入），
 *    Preferences 自身不再加密。不要往这里直接写明文凭据。
 */

import { preferences } from '@kit.ArkData';
// `common`（@ohos.app.ability.common）归属 AbilityKit；BasicServicesKit 里没有它。
// 两个 impl 文件必须用同一个 Kit，否则会一边编译通过一边报"找不到 common"。
import { common } from '@kit.AbilityKit';
import { IPrefBackend } from '../contract/IEnv';
import { ErrCode, toAppError } from '../../model/Types';

const PREF_NAME = 'rdlink_prefs';

/**
 * ⚠️ 本类**只** implements IPrefBackend。
 *
 * 曾经写成 `implements IPrefBackend, IKv`，编译不过 —— 两者都有 getString，
 * 但签名不同：IKv.getString(key) 单参、IPrefBackend.getString(key, def) 双参。
 * ArkTS 不允许同一个成员同时满足两个不兼容的基类型。
 * 而 IKv 在整个工程里没有任何实现者或使用点，是历史遗留，故直接去掉。
 */
export class PreferencesPrefBackend implements IPrefBackend {
  private readonly ctx: common.Context;
  private store: preferences.Preferences | null = null;

  constructor(ctx: common.Context) {
    this.ctx = ctx;
  }

  async open(): Promise<void> {
    if (this.store !== null) {
      return;
    }
    try {
      const opt: preferences.Options = { name: PREF_NAME };
      this.store = await preferences.getPreferences(this.ctx, opt);
    } catch (e) {
      throw toAppError(e, ErrCode.STORAGE);
    }
  }

  private p(): preferences.Preferences {
    if (this.store === null) {
      throw toAppError(new Error('Preferences 未打开'), ErrCode.NOT_INITIALIZED);
    }
    return this.store;
  }

  async getString(key: string, def: string): Promise<string> {
    const v = await this.p().get(key, def);
    return typeof v === 'string' ? v : def;
  }

  async setString(key: string, value: string): Promise<void> {
    const st = this.p();
    await st.put(key, value);
    await st.flush();
  }

  async getNumber(key: string, def: number): Promise<number> {
    const v = await this.p().get(key, def);
    return typeof v === 'number' ? v : def;
  }

  async setNumber(key: string, value: number): Promise<void> {
    const st = this.p();
    await st.put(key, value);
    await st.flush();
  }

  async getBoolean(key: string, def: boolean): Promise<boolean> {
    const v = await this.p().get(key, def);
    return typeof v === 'boolean' ? v : def;
  }

  async setBoolean(key: string, value: boolean): Promise<void> {
    const st = this.p();
    await st.put(key, value);
    await st.flush();
  }

  /**
   * 删除单个键。
   *
   * ⚠️ 登出流程依赖此方法真正把令牌密文从磁盘抹掉（FR-11-10）。
   *    `put(key, '')` 不等于删除 —— 空串仍会在盘上留痕，
   *    必须用 delete + flush。
   */
  async remove(key: string): Promise<void> {
    const st = this.p();
    await st.delete(key);
    await st.flush();
  }

  async flush(): Promise<void> {
    await this.p().flush();
  }
}
