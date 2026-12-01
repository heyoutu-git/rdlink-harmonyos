/**
 * 留痕检索与导出（FR-11-3 / FR-11-4）。
 *
 * ════════════════════════════════════════════════════════════════
 *  ⚠️ 合规红线：本页**没有单条删除入口**，也永远不该有。
 *  ────────────────────────────────────────────────────────────
 *  留痕的价值是"事后可追溯"。一旦提供单条删除，
 *    · 使用者可以抹掉对自己不利的记录，留痕就失去证据能力；
 *    · 审计方无法区分"这条没发生"和"这条被删了"。
 *  因此清理**只能**由保留期策略自动触发（IAuditService.cleanup），
 *  本页只提供检索、筛选、导出三种只读能力。
 *  合约层也同步收紧：IAuditService 不暴露 deleteSession/deleteLogin。
 * ════════════════════════════════════════════════════════════════
 *
 * 展示层再脱敏一次：库里的 IP / 账号名理论上已打码，
 * 但导出与列表是"离开本机的最后一环"，这里用 maskIp / maskAccountName
 * 兜一层（两者幂等），避免将来某条写入路径漏打码而直接外泄。
 *
 * 约束：本页不 import 任何 service/impl/（SL-1）。
 */

import { promptAction } from '@kit.ArkUI';

import { ServiceLocator } from '../service/ServiceLocator';
import {
  defaultLoginQuery,
  defaultSessionQuery
} from '../service/contract/ServiceTypes';
import type {
  ExportOptions,
  ExportResult,
  LoginQuery,
  SessionQuery
} from '../service/contract/ServiceTypes';
import { ExportFormat, LinkType, SessionResult } from '../model/Enums';
import type { LoginRecord, SessionRecord } from '../model/Records';
import { maskAccountName, maskIp } from '../common/Mask';
import { Retention } from '../common/Constants';
import { msToIso } from '../common/Time';
import { toAppError } from '../model/Types';

import { EmptyHint } from '../view/EmptyHint';

const LINK_NAMES: string[] = ['不限', '直连', '中继', '未知'];
const RESULT_NAMES: string[] = ['不限', '成功', '失败', '中断'];

const DAY_MS: number = 24 * 60 * 60 * 1000;

/** 把 yyyy-MM-dd 解析为本地当天零点时间戳；非法返回 0（0 表示不限）。
 *  必须用本地时区而不是 Date.UTC：否则结束日=今天时 toMs 落在北京时间
 *  当天 08:00，把当天上午 8 点之后的记录全部排除（0.4.53 检索为空的根因）。 */
function parseDay(s: string): number {
  const t: string = s.trim();
  if (t.length === 0) {
    return 0;
  }
  const parts: string[] = t.split('-');
  if (parts.length !== 3) {
    return 0;
  }
  const y: number = Number.parseInt(parts[0], 10);
  const m: number = Number.parseInt(parts[1], 10);
  const d: number = Number.parseInt(parts[2], 10);
  if (Number.isNaN(y) || Number.isNaN(m) || Number.isNaN(d)) {
    return 0;
  }
  return new Date(y, m - 1, d, 0, 0, 0, 0).getTime();
}

/** 把 yyyy-MM-dd 解析为本地当天末尾（23:59:59.999）时间戳；非法返回 0。
 *  检索上界必须用「当天末尾」，否则同一天内的记录会被上界切掉。 */
function parseDayEnd(s: string): number {
  const start: number = parseDay(s);
  if (start <= 0) {
    return 0;
  }
  return start + DAY_MS - 1;
}

function actionText(a: string): string {
  if (a === 'login') {
    return '登录';
  }
  if (a === 'logout') {
    return '登出';
  }
  if (a === 'login_fail') {
    return '登录失败';
  }
  if (a === 'token_refresh') {
    return '令牌刷新';
  }
  return a;
}

@Entry
@Component
struct AuditPage {
  @State private accountId: string = '';
  @State private controllerId: string = '';
  @State private controlledId: string = '';
  @State private fromDay: string = '';
  @State private toDay: string = '';
  @State private linkIndex: number = 0;
  @State private resultIndex: number = 0;
  @State private onlyUnreported: boolean = false;
  @State private sessions: SessionRecord[] = [];
  @State private logins: LoginRecord[] = [];
  @State private sessionTotal: number = 0;
  @State private loginTotal: number = 0;
  /** 当前页签下标（0.4.64 自定义 tabBar 配色需要） */
  @State private auditTab: number = 0;
  @State private pending: number = 0;
  @State private formatIndex: number = 0;
  @State private busy: boolean = false;
  @State private lastExport: string = '';

  aboutToAppear(): void {
    this.search();
    this.loadPending();
  }

  private async loadPending(): Promise<void> {
    try {
      this.pending = await ServiceLocator.audit().pendingCount();
    } catch (e) {
      ServiceLocator.log().warn(`读取待补传条数失败: ${toAppError(e).message}`, 'AuditPage');
    }
  }

  /** 界面条件 → 会话检索条件 */
  private buildSessionQuery(): SessionQuery {
    const q: SessionQuery = defaultSessionQuery();
    q.accountId = this.accountId.trim();
    q.controllerId = this.controllerId.trim();
    q.controlledId = this.controlledId.trim();
    q.fromMs = parseDay(this.fromDay);
    q.toMs = parseDayEnd(this.toDay);
    q.linkType = this.linkIndex === 0 ? -1 : this.linkIndex;
    q.result = this.resultIndex === 0 ? -1 : this.resultIndex - 1;
    q.onlyUnreported = this.onlyUnreported;
    q.limit = 200;
    return q;
  }

  private async search(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      const sp = await ServiceLocator.audit().querySessions(this.buildSessionQuery());
      this.sessions = sp.items;
      this.sessionTotal = sp.total;

      const lq: LoginQuery = defaultLoginQuery();
      lq.accountId = this.accountId.trim();
      lq.fromMs = parseDay(this.fromDay);
      lq.toMs = parseDayEnd(this.toDay);
      lq.result = this.resultIndex <= 1 ? -1 : 1;
      lq.limit = 200;
      const lp = await ServiceLocator.audit().queryLogins(lq);
      this.logins = lp.items;
      this.loginTotal = lp.total;
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    } finally {
      this.busy = false;
    }
  }

  private async exportData(kind: string): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      const fmt: ExportFormat = this.formatIndex === 0 ? ExportFormat.CSV : ExportFormat.JSON;
      const ext: string = this.formatIndex === 0 ? 'csv' : 'json';
      const suggested: string = kind === 'session' ? `sessions.${ext}` : `logins.${ext}`;
      // 落地位置由用户在系统文件选择器中选定，应用不申请存储权限
      const uri: string = await ServiceLocator.system().pickSaveFile(suggested);
      if (uri.length === 0) {
        promptAction.showToast({ message: '已取消导出', duration: 1500 });
        return;
      }
      const q: SessionQuery = this.buildSessionQuery();
      const opts: ExportOptions = {
        format: fmt,
        maskIp: true,
        fromMs: q.fromMs,
        toMs: q.toMs,
        targetUri: uri
      };
      const res: ExportResult = kind === 'session'
        ? await ServiceLocator.audit().exportSessions(opts)
        : await ServiceLocator.audit().exportLogins(opts);
      // 0.4.65 修复（华为审核问题 2）：此前漏调 writeToUri，选择器只创建了空文件。
      // service 只生成不落盘，落盘责任在本页（契约：pickSaveFile + writeToUri）。
      await ServiceLocator.system().writeToUri(uri, res.content);
      this.lastExport = `已导出 ${res.rowCount} 行 / ${res.bytes} 字节`;
      promptAction.showToast({ message: this.lastExport, duration: 2500 });
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    } finally {
      this.busy = false;
    }
  }

  private setRange(days: number): void {
    if (days <= 0) {
      this.fromDay = '';
      this.toDay = '';
      return;
    }
    const now: number = ServiceLocator.nowMs();
    const from: number = now - days * DAY_MS;
    this.fromDay = msToIso(from).substring(0, 10);
    this.toDay = msToIso(now).substring(0, 10);
  }

  @Builder
  sessionCard(rec: SessionRecord) {
    Column() {
      Row() {
        Text(rec.controlled_id)
          .fontSize(14)
          .fontColor('#E6EDF7')
          .layoutWeight(1)
        Text(rec.result === SessionResult.SUCCESS ? '成功'
          : (rec.result === SessionResult.FAILURE ? '失败' : '中断'))
          .fontSize(12)
          .fontColor(rec.result === SessionResult.SUCCESS ? '#2BA471' : '#E8A33D')
      }
      .width('100%')

      Text(`开始：${msToIso(rec.started_at)}`)
        .fontSize(11)
        .fontColor('#8FA3BF')
        .margin({ top: 4 })
        .width('100%')
      Text(`链路：${rec.link_type === LinkType.DIRECT ? '直连' : (rec.link_type === LinkType.RELAY ? '中继' : '未知')}`
        + ` · 时长：${rec.duration_ms === null ? '—' : `${Math.round(rec.duration_ms / 1000)} 秒`}`)
        .fontSize(11)
        .fontColor('#8FA3BF')
        .margin({ top: 2 })
        .width('100%')
      Text(`本机 IP：${rec.local_ip_masked === null ? '—' : maskIp(rec.local_ip_masked)}`
        + ` · 对端 IP：${rec.remote_ip_masked === null ? '—' : maskIp(rec.remote_ip_masked)}`)
        .fontSize(11)
        .fontColor('#8FA3BF')
        .margin({ top: 2 })
        .width('100%')
      if (rec.fail_reason !== null && rec.fail_reason.length > 0) {
        Text(`失败原因：${rec.fail_reason}`)
          .fontSize(11)
          .fontColor('#D9534F')
          .margin({ top: 2 })
          .width('100%')
      }
      Text(rec.reported === 1 ? '已上报' : '未上报')
        .fontSize(11)
        .fontColor(rec.reported === 1 ? '#2BA471' : '#8FA3BF')
        .margin({ top: 2 })
        .width('100%')
    }
    .width('100%')
    .padding(12)
    .borderRadius(10)
    .backgroundColor('#12294A')
    .margin({ bottom: 8 })
  }

  @Builder
  loginCard(rec: LoginRecord) {
    Column() {
      Row() {
        Text(actionText(rec.action))
          .fontSize(14)
          .fontColor('#E6EDF7')
          .layoutWeight(1)
        Text(rec.result === 0 ? '成功' : '失败')
          .fontSize(12)
          .fontColor(rec.result === 0 ? '#2BA471' : '#D9534F')
      }
      .width('100%')

      Text(`账号：${rec.account_name === null ? '—' : maskAccountName(rec.account_name)}`)
        .fontSize(11)
        .fontColor('#8FA3BF')
        .margin({ top: 4 })
        .width('100%')
      Text(`时间：${msToIso(rec.ts)}`)
        .fontSize(11)
        .fontColor('#8FA3BF')
        .margin({ top: 2 })
        .width('100%')
      if (rec.fail_reason !== null && rec.fail_reason.length > 0) {
        Text(`原因：${rec.fail_reason}`)
          .fontSize(11)
          .fontColor('#D9534F')
          .margin({ top: 2 })
          .width('100%')
      }
    }
    .width('100%')
    .padding(12)
    .borderRadius(10)
    .backgroundColor('#12294A')
    .margin({ bottom: 8 })
  }

  /**
   * 页签标题（0.4.64）：默认 tabBar 文字色随系统主题，浅色模式下深灰字压深蓝 bar
   * 对比度仅 ~1.27（华为上架检测不通过项，MatePad 实测）。改显式配色：
   * 未选中 #9FB3D1（对深底 ≈8:1）、选中 #E6EDF7（≈12:1）。
   */
  @Builder
  tabTitle(title: string, idx: number, count: number) {
    Text(`${title}（${count}）`)
      .fontSize(14)
      .fontColor(this.auditTab === idx ? '#E6EDF7' : '#9FB3D1')
      .padding({ left: 14, right: 14, top: 10, bottom: 10 })
  }

  build() {
    Scroll() {
      Column() {
        Text('留痕检索')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor('#E6EDF7')
          .width('100%')

        Text(`记录按保留期自动清理（下限 ${Retention.MIN_DAYS} 天），本页不提供单条删除。`)
          .fontSize(12)
          .fontColor('#E8A33D')
          .margin({ top: 6 })
          .width('100%')

        // ── 筛选条件 ─────────────────────────────────────────
        Column() {
          TextInput({ placeholder: '账号 ID（留空表示不限）', text: this.accountId })
            .fontSize(14)
            .fontColor('#E6EDF7')
            .placeholderColor('#8FA3BF')
            .backgroundColor('#0B1F3A')
            .borderRadius(8)
            .onChange((v: string) => {
              this.accountId = v;
            })

          TextInput({ placeholder: '控制端 ID（留空表示不限）', text: this.controllerId })
            .fontSize(14)
            .fontColor('#E6EDF7')
            .placeholderColor('#8FA3BF')
            .backgroundColor('#0B1F3A')
            .borderRadius(8)
            .margin({ top: 8 })
            .onChange((v: string) => {
              this.controllerId = v;
            })

          TextInput({ placeholder: '被控端 ID（留空表示不限）', text: this.controlledId })
            .fontSize(14)
            .fontColor('#E6EDF7')
            .placeholderColor('#8FA3BF')
            .backgroundColor('#0B1F3A')
            .borderRadius(8)
            .margin({ top: 8 })
            .onChange((v: string) => {
              this.controlledId = v;
            })

          Row() {
            TextInput({ placeholder: '起始日期 yyyy-MM-dd', text: this.fromDay })
              .layoutWeight(1)
              .fontSize(13)
              .fontColor('#E6EDF7')
              .placeholderColor('#8FA3BF')
              .backgroundColor('#0B1F3A')
              .borderRadius(8)
              .onChange((v: string) => {
                this.fromDay = v;
              })
            TextInput({ placeholder: '结束日期 yyyy-MM-dd', text: this.toDay })
              .layoutWeight(1)
              .margin({ left: 8 })
              .fontSize(13)
              .fontColor('#E6EDF7')
              .placeholderColor('#8FA3BF')
              .backgroundColor('#0B1F3A')
              .borderRadius(8)
              .onChange((v: string) => {
                this.toDay = v;
              })
          }
          .width('100%')
          .margin({ top: 8 })

          Flex({ wrap: FlexWrap.Wrap }) {
            Button('近 7 天')
              .fontSize(12)
              .height(30)
              .margin({ right: 6, top: 8 })
              .backgroundColor('#12294A')
              .fontColor('#E6EDF7')
              .onClick(() => {
                this.setRange(7);
              })
            Button('近 30 天')
              .fontSize(12)
              .height(30)
              .margin({ right: 6, top: 8 })
              .backgroundColor('#12294A')
              .fontColor('#E6EDF7')
              .onClick(() => {
                this.setRange(30);
              })
            Button('近 180 天')
              .fontSize(12)
              .height(30)
              .margin({ right: 6, top: 8 })
              .backgroundColor('#12294A')
              .fontColor('#E6EDF7')
              .onClick(() => {
                this.setRange(180);
              })
            Button('不限时间')
              .fontSize(12)
              .height(30)
              .margin({ top: 8 })
              .backgroundColor('#12294A')
              .fontColor('#E6EDF7')
              .onClick(() => {
                this.setRange(0);
              })
          }
          .width('100%')

          Row() {
            Text('链路')
              .fontSize(13)
              .fontColor('#E6EDF7')
            Select(LINK_NAMES.map((n: string) => {
              const opt: SelectOption = { value: n };
              return opt;
            }))
              .selected(this.linkIndex)
              .value(LINK_NAMES[this.linkIndex])
              // Select 没有 .fontSize()，字号归通用属性 .font() 管
              .font({ size: 12 })
              .fontColor('#E6EDF7')
              .backgroundColor('#0B1F3A')
              .height(32)
              .layoutWeight(1)
              .margin({ left: 8 })
              .onSelect((i: number) => {
                this.linkIndex = i;
              })
          }
          .width('100%')
          .margin({ top: 10 })

          Row() {
            Text('结果')
              .fontSize(13)
              .fontColor('#E6EDF7')
            Select(RESULT_NAMES.map((n: string) => {
              const opt: SelectOption = { value: n };
              return opt;
            }))
              .selected(this.resultIndex)
              .value(RESULT_NAMES[this.resultIndex])
              // Select 没有 .fontSize()，字号归通用属性 .font() 管
              .font({ size: 12 })
              .fontColor('#E6EDF7')
              .backgroundColor('#0B1F3A')
              .height(32)
              .layoutWeight(1)
              .margin({ left: 8 })
              .onSelect((i: number) => {
                this.resultIndex = i;
              })
          }
          .width('100%')
          .margin({ top: 8 })

          Row() {
            Checkbox()
              .select(this.onlyUnreported)
              .selectedColor('#1B6BFF')
              .onChange((v: boolean) => {
                this.onlyUnreported = v;
              })
            Text('仅看未上报')
              .fontSize(13)
              .fontColor('#E6EDF7')
              .margin({ left: 6 })
            Blank()
            Text(`待补传 ${this.pending} 条`)
              .fontSize(12)
              .fontColor(this.pending > 0 ? '#E8A33D' : '#8FA3BF')
          }
          .width('100%')
          .margin({ top: 8 })

          Button(this.busy ? '检索中…' : '检索')
            .width('100%')
            .height(40)
            .fontSize(14)
            .margin({ top: 12 })
            .backgroundColor('#1B6BFF')
            .onClick(() => {
              this.search();
            })
        }
        .width('100%')
        .padding(14)
        .borderRadius(12)
        .backgroundColor('#12294A')
        .margin({ top: 12 })

        // ── 导出 ─────────────────────────────────────────────
        Column() {
          Row() {
            Text('导出格式')
              .fontSize(13)
              .fontColor('#E6EDF7')
            Select(['CSV', 'JSON'].map((n: string) => {
              const opt: SelectOption = { value: n };
              return opt;
            }))
              .selected(this.formatIndex)
              .value(this.formatIndex === 0 ? 'CSV' : 'JSON')
              // Select 没有 .fontSize()，字号归通用属性 .font() 管
              .font({ size: 12 })
              .fontColor('#E6EDF7')
              .backgroundColor('#0B1F3A')
              .height(32)
              .layoutWeight(1)
              .margin({ left: 8 })
              .onSelect((i: number) => {
                this.formatIndex = i;
              })
          }
          .width('100%')

          Row() {
            Button('导出会话')
              .fontSize(13)
              .height(36)
              .layoutWeight(1)
              .backgroundColor('#1B6BFF')
              .onClick(() => {
                this.exportData('session');
              })
            Button('导出登录')
              .fontSize(13)
              .height(36)
              .layoutWeight(1)
              .margin({ left: 8 })
              .backgroundColor('#12294A')
              .fontColor('#E6EDF7')
              .onClick(() => {
                this.exportData('login');
              })
          }
          .width('100%')
          .margin({ top: 10 })

          Text('导出文件中的 IP 与账号名一律打码；导出位置由你在系统文件选择器中指定。')
            .fontSize(11)
            .fontColor('#8FA3BF')
            .margin({ top: 8 })
            .width('100%')

          if (this.lastExport.length > 0) {
            Text(this.lastExport)
              .fontSize(12)
              .fontColor('#2BA471')
              .margin({ top: 6 })
              .width('100%')
          }
        }
        .width('100%')
        .padding(14)
        .borderRadius(12)
        .backgroundColor('#12294A')
        .margin({ top: 12 })

        // ── 结果 ─────────────────────────────────────────────
        Tabs({ barPosition: BarPosition.Start }) {
          TabContent() {
            List({ space: 0 }) {
              if (this.sessions.length === 0) {
                ListItem() {
                  EmptyHint({
                    icon: '🗂',
                    title: '没有符合条件的会话记录',
                    message: '可放宽时间范围或清空筛选条件后重试',
                    actionText: '',
                    onAction: (): void => {
                    }
                  })
                }
              } else {
                ForEach(this.sessions, (rec: SessionRecord) => {
                  ListItem() {
                    this.sessionCard(rec)
                  }
                }, (rec: SessionRecord) => rec.session_id)
              }
            }
            .width('100%')
            .height('100%')
            .padding({ left: 8, right: 8, top: 8 })
            .edgeEffect(EdgeEffect.Spring)
          }
          .tabBar(this.tabTitle('会话', 0, this.sessionTotal))

          TabContent() {
            List({ space: 0 }) {
              if (this.logins.length === 0) {
                ListItem() {
                  EmptyHint({
                    icon: '🔑',
                    title: '没有符合条件的登录记录',
                    message: '登录成功与失败都会记录，但不包含密码',
                    actionText: '',
                    onAction: (): void => {
                    }
                  })
                }
              } else {
                ForEach(this.logins, (rec: LoginRecord) => {
                  ListItem() {
                    this.loginCard(rec)
                  }
                }, (rec: LoginRecord) => `${rec.id}`)
              }
            }
            .width('100%')
            .height('100%')
            .padding({ left: 8, right: 8, top: 8 })
            .edgeEffect(EdgeEffect.Spring)
          }
          .tabBar(this.tabTitle('登录', 1, this.loginTotal))
        }
        .width('100%')
        .height(520)
        .margin({ top: 12 })
        .barBackgroundColor('#0B1F3A')
        .onChange((i: number) => {
          this.auditTab = i;
        })
      }
      .width('100%')
      .padding(16)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0B1F3A')
    .scrollBar(BarState.Auto)
    // 0.4.64 边界越界规范：滑到边界给回弹效果（华为上架检测 UX 警告项）
    .edgeEffect(EdgeEffect.Spring)
  }
}
