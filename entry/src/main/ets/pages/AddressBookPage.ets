/**
 * 地址簿（FR-04）—— 0.5.01 增强：备注 + 批量选择 + 分组管理。
 *
 * 数据来源刻意分成两路，不要合并：
 *   · **peer 表**（IStoreService）—— 用户手工维护的"通讯录"，带备注（alias）、分组、收藏；
 *   · **session_record**（IAuditService.querySessions）—— 实际发生过的连接。
 *   两者含义不同：地址簿里没连过的条目不该出现在"最近连接"里，
 *   反过来最近连接也可能来自一次没保存的临时 ID。混在一起会让用户
 *   误以为"删掉一条就能抹掉连接历史"，进而对留痕合规性产生误解。
 *
 * 0.5.01 的存储归一（用户反馈："连接页收藏了，地址簿里看不到"）：
 *   连接页的收藏已改为直接写 peer 表的 is_fav，本页与连接页**同源**，
 *   不会再出现"两边各存一套、互相看不见"。
 *
 * 约束：本页不 import 任何 service/impl/（SL-1）。
 */

import { promptAction, router } from '@kit.ArkUI';

import { ServiceLocator } from '../service/ServiceLocator';
import { defaultSessionQuery } from '../service/contract/ServiceTypes';
import type { SessionQuery } from '../service/contract/ServiceTypes';
import type { Peer, PeerGroup, SessionRecord } from '../model/Records';
import { relativeTime } from '../common/Time';
import { platformIcon, peerListTitle } from '../common/Platform';
import { toAppError } from '../model/Types';
import {
  PEER_ALIAS_MAX,
  newPeer,
  normalizeAlias,
  peerTitle,
  peerSubtitle,
  peerWithAlias,
  peerWithFav,
  peerWithGroup
} from '../common/PeerBook';

import { EmptyHint } from '../view/EmptyHint';

/** 与 SessionPage 约定的传值键 */
const KEY_PENDING_PEER: string = 'rdlink.pending_peer_id';

const RECENT_LIMIT: number = 30;

/**
 * 分组桶。
 *
 * 为什么不用 Map<number, Peer[]>：ArkTS 的容器在 @State 下不具备细粒度观测能力，
 * 数组 + 已声明接口是渲染层最稳妥的组合。
 */
interface GroupBucket {
  id: number;
  name: string;
  peers: Peer[];
}

@Entry
@Component
struct AddressBookPage {
  @State private peers: Peer[] = [];
  @State private groups: PeerGroup[] = [];
  @State private buckets: GroupBucket[] = [];
  @State private recent: SessionRecord[] = [];
  @State private newPeerId: string = '';
  @State private loading: boolean = false;
  /** 当前页签下标（0.4.64 自定义 tabBar 配色需要） */
  @State private addrTab: number = 0;

  // ── 0.5.01：批量选择 ────────────────────────────────────────
  /** 多选模式开关：开启后点条目=勾选而非连接 */
  @State private multiSelect: boolean = false;
  /** 已勾选的对端 ID */
  @State private selected: string[] = [];

  // ── 0.5.01：备注编辑弹层 ────────────────────────────────────
  @State private editOpen: boolean = false;
  @State private editPeerId: string = '';
  @State private editAlias: string = '';

  // ── 0.5.01：分组选择弹层 ────────────────────────────────────
  @State private groupOpen: boolean = false;
  @State private newGroupName: string = '';

  // ── 0.5.01：删除确认弹层 ────────────────────────────────────
  @State private confirmOpen: boolean = false;

  aboutToAppear(): void {
    this.reload();
  }

  private async reload(): Promise<void> {
    this.loading = true;
    try {
      this.peers = await ServiceLocator.store().listPeers();
      this.groups = await ServiceLocator.store().listGroups();
      this.buckets = this.buildBuckets();
      const q: SessionQuery = defaultSessionQuery();
      q.limit = RECENT_LIMIT;
      const page = await ServiceLocator.audit().querySessions(q);
      this.recent = page.items;
      // 勾选集合按现存条目收敛（被删/被移走的条目不能留在勾选里）
      const alive: string[] = [];
      for (const sid of this.selected) {
        if (this.peers.some((p: Peer): boolean => p.peer_id === sid)) {
          alive.push(sid);
        }
      }
      this.selected = alive;
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    } finally {
      this.loading = false;
    }
  }

  private buildBuckets(): GroupBucket[] {
    const out: GroupBucket[] = [];
    for (let i = 0; i < this.groups.length; i++) {
      const g: PeerGroup = this.groups[i];
      const bucket: GroupBucket = { id: g.group_id, name: g.name, peers: [] };
      for (let j = 0; j < this.peers.length; j++) {
        if (this.peers[j].group_id !== null && this.peers[j].group_id === g.group_id) {
          bucket.peers.push(this.peers[j]);
        }
      }
      out.push(bucket);
    }
    const ungrouped: GroupBucket = { id: 0, name: '未分组', peers: [] };
    for (let i = 0; i < this.peers.length; i++) {
      if (this.peers[i].group_id === null) {
        ungrouped.peers.push(this.peers[i]);
      }
    }
    if (ungrouped.peers.length > 0) {
      out.push(ungrouped);
    }
    return out;
  }

  private async addPeer(): Promise<void> {
    const id: string = this.newPeerId.trim();
    if (id.length === 0) {
      promptAction.showToast({ message: '请输入对端 ID', duration: 2000 });
      return;
    }
    try {
      // 已存在则不覆盖备注/分组（整行替换语义下会丢字段，这里先查后写）
      const hit = this.peers.find((p: Peer): boolean => p.peer_id === id);
      if (hit !== undefined) {
        promptAction.showToast({ message: '该设备已在地址簿中', duration: 1800 });
        this.newPeerId = '';
        return;
      }
      await ServiceLocator.store().upsertPeer(newPeer(id, ServiceLocator.nowMs()));
      this.newPeerId = '';
      promptAction.showToast({ message: '已加入地址簿', duration: 1500 });
      this.reload();
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    }
  }

  private async toggleFav(p: Peer): Promise<void> {
    try {
      await ServiceLocator.store().upsertPeer(peerWithFav(p, p.is_fav === 1 ? 0 : 1));
      this.reload();
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    }
  }

  private async connect(peerId: string): Promise<void> {
    try {
      AppStorage.setOrCreate<string>(KEY_PENDING_PEER, peerId);
      await router.pushUrl({ url: 'pages/SessionPage' });
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    }
  }

  // ── 0.5.01：批量选择 ────────────────────────────────────────

  private isSelected(peerId: string): boolean {
    return this.selected.indexOf(peerId) >= 0;
  }

  /** 勾选/取消勾选（多选模式下点条目） */
  private toggleSelect(peerId: string): void {
    const idx: number = this.selected.indexOf(peerId);
    if (idx >= 0) {
      this.selected.splice(idx, 1);
    } else {
      this.selected.push(peerId);
    }
    this.selected = this.selected.slice(); // 重新赋值触发 @State 刷新
  }

  /** 进入/退出多选模式 */
  private toggleMultiSelect(): void {
    this.multiSelect = !this.multiSelect;
    this.selected = [];
  }

  /** 全选当前页签可见的条目 */
  private selectAll(): void {
    const ids: string[] = [];
    for (const p of this.peers) {
      ids.push(p.peer_id);
    }
    this.selected = ids;
  }

  /** 批量收藏 / 批量取消收藏 */
  private async batchSetFav(isFav: number): Promise<void> {
    if (this.selected.length === 0) {
      return;
    }
    try {
      let n: number = 0;
      for (const sid of this.selected) {
        const p = this.peers.find((x: Peer): boolean => x.peer_id === sid);
        if (p === undefined) {
          continue;
        }
        if (p.is_fav === isFav) {
          continue; // 已是目标态，不重复写库
        }
        await ServiceLocator.store().upsertPeer(peerWithFav(p, isFav));
        n++;
      }
      promptAction.showToast({
        message: isFav === 1 ? `已收藏 ${n} 台` : `已取消收藏 ${n} 台`,
        duration: 1600
      });
      this.selected = [];
      this.reload();
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    }
  }

  /** 批量移入分组（groupId=null 表示移出分组） */
  private async batchMoveGroup(groupId: number | null): Promise<void> {
    if (this.selected.length === 0) {
      return;
    }
    try {
      let n: number = 0;
      for (const sid of this.selected) {
        const p = this.peers.find((x: Peer): boolean => x.peer_id === sid);
        if (p === undefined) {
          continue;
        }
        if (p.group_id === groupId) {
          continue;
        }
        await ServiceLocator.store().upsertPeer(peerWithGroup(p, groupId));
        n++;
      }
      promptAction.showToast({ message: `已移动 ${n} 台`, duration: 1600 });
      this.selected = [];
      this.groupOpen = false;
      this.reload();
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    }
  }

  /** 批量删除（弹层二次确认，防误删） */
  private async batchDelete(): Promise<void> {
    if (this.selected.length === 0) {
      return;
    }
    try {
      let n: number = 0;
      for (const sid of this.selected) {
        await ServiceLocator.store().deletePeer(sid);
        n++;
      }
      promptAction.showToast({ message: `已删除 ${n} 台`, duration: 1600 });
      this.selected = [];
      this.confirmOpen = false;
      this.reload();
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    }
  }

  // ── 0.5.01：备注编辑 ────────────────────────────────────────

  private openAliasEditor(p: Peer): void {
    this.editPeerId = p.peer_id;
    this.editAlias = p.alias !== null ? p.alias : '';
    this.editOpen = true;
  }

  private async saveAlias(): Promise<void> {
    const id: string = this.editPeerId;
    if (id.length === 0) {
      this.editOpen = false;
      return;
    }
    try {
      const p = this.peers.find((x: Peer): boolean => x.peer_id === id);
      if (p !== undefined) {
        // 空串 = 显式清空备注；非空 = 规范化（去空白 + 截断）
        await ServiceLocator.store().upsertPeer(peerWithAlias(p, normalizeAlias(this.editAlias)));
      }
      this.editOpen = false;
      this.editAlias = '';
      this.editPeerId = '';
      this.reload();
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    }
  }

  // ── 0.5.01：分组管理 ────────────────────────────────────────

  /** 新建分组（group_id=0 表示新增，upsertGroup 内部按此分流） */
  private async createGroup(): Promise<void> {
    const name: string = this.newGroupName.trim();
    if (name.length === 0) {
      promptAction.showToast({ message: '请输入分组名称', duration: 1800 });
      return;
    }
    try {
      await ServiceLocator.store().upsertGroup({
        group_id: 0,
        name: name,
        sort_order: this.groups.length + 1
      });
      this.newGroupName = '';
      promptAction.showToast({ message: '分组已创建', duration: 1500 });
      this.reload();
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    }
  }

  private favorites(): Peer[] {
    const out: Peer[] = [];
    for (let i = 0; i < this.peers.length; i++) {
      if (this.peers[i].is_fav === 1) {
        out.push(this.peers[i]);
      }
    }
    return out;
  }

  // ── 渲染 ────────────────────────────────────────────────────

  @Builder
  peerRow(p: Peer) {
    Row() {
      if (this.multiSelect) {
        // 多选模式的勾选框：与主内容并排，点了只勾选不连接
        Text(this.isSelected(p.peer_id) ? '☑' : '☐')
          .fontSize(20)
          .fontColor(this.isSelected(p.peer_id) ? '#1B6BFF' : '#8FA3BF')
          .width(28)
          .onClick(() => {
            this.toggleSelect(p.peer_id);
          })
      }

      Column() {
        Text(peerTitle(p))
          .fontSize(14)
          .fontColor('#E6EDF7')
        Text(p.peer_id)
          .fontSize(11)
          .fontColor('#8FA3BF')
          .fontFamily('monospace')
          .margin({ top: 2 })
        if (peerSubtitle(p, ServiceLocator.nowMs()).length > 0) {
          Text(peerSubtitle(p, ServiceLocator.nowMs()))
            .fontSize(11)
            .fontColor('#8FA3BF')
            .margin({ top: 2 })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      if (!this.multiSelect) {
        // 备注编辑入口：点铅笔打开编辑弹层
        Button('✎')
          .fontSize(15)
          .height(30)
          .width(36)
          .backgroundColor('#12294A')
          .fontColor(p.alias !== null && p.alias.length > 0 ? '#1B6BFF' : '#8FA3BF')
          .onClick(() => {
            this.openAliasEditor(p);
          })
      }

      Button(p.is_fav === 1 ? '★' : '☆')
        .fontSize(16)
        .height(30)
        .width(40)
        .margin({ left: 4 })
        .backgroundColor('#12294A')
        .fontColor(p.is_fav === 1 ? '#E8A33D' : '#8FA3BF')
        .onClick(() => {
          this.toggleFav(p);
        })

      if (!this.multiSelect) {
        Button('连接')
          .fontSize(12)
          .height(30)
          .margin({ left: 6 })
          .backgroundColor('#1B6BFF')
          .onClick(() => {
            this.connect(p.peer_id);
          })
      }
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .borderRadius(10)
    .backgroundColor('#12294A')
    .margin({ bottom: 8 })
    .onClick(() => {
      if (this.multiSelect) {
        this.toggleSelect(p.peer_id);
      }
    })
  }

  @Builder
  recentRow(rec: SessionRecord) {
    Row() {
      Text(platformIcon(rec.controlled_platform))
        .fontSize(22)
        .margin({ right: 10 })
      Column() {
        Text(peerListTitle(rec.controlled_hostname, rec.controlled_id))
          .fontSize(14)
          .fontColor('#E6EDF7')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(`${rec.controlled_id} · 发起于 ${relativeTime(ServiceLocator.nowMs(), rec.started_at)}`)
          .fontSize(11)
          .fontColor('#8FA3BF')
          .margin({ top: 2 })
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Button('重连')
        .fontSize(12)
        .height(30)
        .backgroundColor('#1B6BFF')
        .onClick(() => {
          this.connect(rec.controlled_id);
        })
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .borderRadius(10)
    .backgroundColor('#12294A')
    .margin({ bottom: 8 })
    .onClick(() => {
      // 0.4.24：整行可点 = 再连接（与首页最近连接一致）。
      this.connect(rec.controlled_id);
    })
  }

  /**
   * 页签标题（0.4.64）：默认 tabBar 文字色跟随系统主题，浅色模式下深灰字压
   * 深蓝 bar（#0B1F3A）对比度仅 ~1.27（华为上架检测不通过项）。
   * 改显式配色：未选中 #9FB3D1（对深底 ≈8:1）、选中 #E6EDF7（≈12:1）。
   */
  @Builder
  tabTitle(title: string, idx: number) {
    Text(title)
      .fontSize(14)
      .fontColor(this.addrTab === idx ? '#E6EDF7' : '#9FB3D1')
      .padding({ left: 14, right: 14, top: 10, bottom: 10 })
  }

  /** 顶部操作区（多选开关 + 已选计数） */
  @Builder
  topActions() {
    Row({ space: 8 }) {
      Text(this.multiSelect ? `已选 ${this.selected.length} 台` : '')
        .fontSize(12)
        .fontColor('#8FA3BF')
        .layoutWeight(1)
      if (this.multiSelect) {
        Button('全选')
          .fontSize(12)
          .height(28)
          .backgroundColor('#12294A')
          .fontColor('#E6EDF7')
          .onClick(() => {
            this.selectAll();
          })
      }
      Button(this.multiSelect ? '完成' : '多选')
        .fontSize(12)
        .height(30)
        .backgroundColor('#12294A')
        .fontColor('#E6EDF7')
        .onClick(() => {
          this.toggleMultiSelect();
        })
    }
    .width('100%')
    .padding({ left: 16, right: 16, bottom: 6 })
  }

  /** 多选模式底部批量操作条 */
  @Builder
  batchBar() {
    Row({ space: 6 }) {
      Button('收藏')
        .fontSize(12)
        .height(38)
        .layoutWeight(1)
        .backgroundColor('#1A3557')
        .fontColor('#E6EDF7')
        .onClick(() => {
          this.batchSetFav(1);
        })
      Button('取消收藏')
        .fontSize(12)
        .height(38)
        .layoutWeight(1)
        .backgroundColor('#1A3557')
        .fontColor('#E6EDF7')
        .onClick(() => {
          this.batchSetFav(0);
        })
      Button('移动分组')
        .fontSize(12)
        .height(38)
        .layoutWeight(1)
        .backgroundColor('#1A3557')
        .fontColor('#E6EDF7')
        .onClick(() => {
          this.groupOpen = true;
        })
      Button('删除')
        .fontSize(12)
        .height(38)
        .layoutWeight(1)
        .backgroundColor('#7A2B2B')
        .fontColor('#FFD9D9')
        .onClick(() => {
          this.confirmOpen = true;
        })
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .backgroundColor('#0B1F3A')
  }

  /** 备注编辑弹层（遮罩 + 卡片） */
  @Builder
  aliasEditor() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#99000000')
        .onClick(() => {
          this.editOpen = false;
        })

      Column() {
        Text('编辑备注')
          .fontSize(17)
          .fontWeight(FontWeight.Bold)
          .fontColor('#E6EDF7')
          .width('100%')
          .margin({ bottom: 6 })

        Text('备注用来区分这是哪位的设备，例如「张三的办公机」。')
          .fontSize(12)
          .fontColor('#8FA3BF')
          .width('100%')
          .margin({ bottom: 10 })

        TextInput({ placeholder: '备注（留空表示清除）', text: this.editAlias })
          .fontSize(15)
          .fontColor('#E6EDF7')
          .placeholderColor('#8FA3BF')
          .backgroundColor('#0B1F3A')
          .borderRadius(8)
          .maxLength(PEER_ALIAS_MAX)
          .onChange((v: string) => {
            this.editAlias = v;
          })

        Row({ space: 10 }) {
          Button('取消')
            .fontSize(14)
            .height(42)
            .layoutWeight(1)
            .backgroundColor('#1A3557')
            .fontColor('#E6EDF7')
            .onClick(() => {
              this.editOpen = false;
            })
          Button('保存')
            .fontSize(14)
            .height(42)
            .layoutWeight(1)
            .backgroundColor('#1B6BFF')
            .onClick(() => {
              this.saveAlias();
            })
        }
        .width('100%')
        .margin({ top: 14 })
      }
      .width('82%')
      .padding(18)
      .borderRadius(14)
      .backgroundColor('#12294A')
    }
    .width('100%')
    .height('100%')
  }

  /** 分组选择弹层（含新建分组） */
  @Builder
  groupPicker() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#99000000')
        .onClick(() => {
          this.groupOpen = false;
        })

      Column() {
        Text('移动到分组')
          .fontSize(17)
          .fontWeight(FontWeight.Bold)
          .fontColor('#E6EDF7')
          .width('100%')
          .margin({ bottom: 8 })

        Scroll() {
          Column({ space: 6 }) {
            Button('移出分组')
              .fontSize(13)
              .height(36)
              .width('100%')
              .backgroundColor('#1A3557')
              .fontColor('#E6EDF7')
              .onClick(() => {
                this.batchMoveGroup(null);
              })
            ForEach(this.groups, (g: PeerGroup) => {
              Button(g.name)
                .fontSize(13)
                .height(36)
                .width('100%')
                .backgroundColor('#1A3557')
                .fontColor('#E6EDF7')
                .onClick(() => {
                  this.batchMoveGroup(g.group_id);
                })
            }, (g: PeerGroup) => `${g.group_id}`)
          }
          .width('100%')
        }
        .width('100%')
        .constraintSize({ maxHeight: 220 })

        Row({ space: 8 }) {
          TextInput({ placeholder: '新建分组名', text: this.newGroupName })
            .layoutWeight(1)
            .fontSize(13)
            .fontColor('#E6EDF7')
            .placeholderColor('#8FA3BF')
            .backgroundColor('#0B1F3A')
            .borderRadius(8)
            .onChange((v: string) => {
              this.newGroupName = v;
            })
          Button('创建')
            .fontSize(12)
            .height(34)
            .backgroundColor('#1B6BFF')
            .onClick(() => {
              this.createGroup();
            })
        }
        .width('100%')
        .margin({ top: 10 })

        Button('关闭')
          .fontSize(13)
          .height(38)
          .width('100%')
          .backgroundColor('#12294A')
          .fontColor('#8FA3BF')
          .margin({ top: 10 })
          .onClick(() => {
            this.groupOpen = false;
          })
      }
      .width('82%')
      .padding(18)
      .borderRadius(14)
      .backgroundColor('#12294A')
    }
    .width('100%')
    .height('100%')
  }

  /** 删除二次确认弹层 */
  @Builder
  deleteConfirm() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#99000000')
        .onClick(() => {
          this.confirmOpen = false;
        })

      Column() {
        Text('删除确认')
          .fontSize(17)
          .fontWeight(FontWeight.Bold)
          .fontColor('#E6EDF7')
          .width('100%')
          .margin({ bottom: 8 })
        Text(`将从地址簿删除选中的 ${this.selected.length} 台设备。\n这只删除地址簿条目，不影响会话留痕。`)
          .fontSize(13)
          .fontColor('#8FA3BF')
          .width('100%')
          .lineHeight(20)
        Row({ space: 10 }) {
          Button('取消')
            .fontSize(14)
            .height(42)
            .layoutWeight(1)
            .backgroundColor('#1A3557')
            .fontColor('#E6EDF7')
            .onClick(() => {
              this.confirmOpen = false;
            })
          Button('删除')
            .fontSize(14)
            .height(42)
            .layoutWeight(1)
            .backgroundColor('#7A2B2B')
            .fontColor('#FFD9D9')
            .onClick(() => {
              this.batchDelete();
            })
        }
        .width('100%')
        .margin({ top: 14 })
      }
      .width('82%')
      .padding(18)
      .borderRadius(14)
      .backgroundColor('#12294A')
    }
    .width('100%')
    .height('100%')
  }

  build() {
    Stack() {
      Column() {
        Row() {
          Text('地址簿')
            .fontSize(18)
            .fontWeight(FontWeight.Bold)
            .fontColor('#E6EDF7')
            .layoutWeight(1)
          Button('刷新')
            .fontSize(12)
            .height(30)
            .backgroundColor('#12294A')
            .fontColor('#E6EDF7')
            .onClick(() => {
              this.reload();
            })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 8 })

        this.topActions()

        Row() {
          TextInput({ placeholder: '输入对端 ID 加入地址簿', text: this.newPeerId })
            .layoutWeight(1)
            .fontSize(14)
            .fontColor('#E6EDF7')
            .placeholderColor('#8FA3BF')
            .backgroundColor('#12294A')
            .borderRadius(8)
            .onChange((v: string) => {
              this.newPeerId = v;
            })
          Button('添加')
            .fontSize(12)
            .height(36)
            .margin({ left: 8 })
            .backgroundColor('#1B6BFF')
            .onClick(() => {
              this.addPeer();
            })
        }
        .width('100%')
        .padding({ left: 16, right: 16, bottom: 8 })

        Tabs({ barPosition: BarPosition.Start }) {
          TabContent() {
            List({ space: 0 }) {
              if (this.recent.length === 0) {
                ListItem() {
                  EmptyHint({
                    icon: '🕘',
                    title: '暂无连接记录',
                    message: '会话结束后会在这里留下记录；记录按保留期自动清理，不可手工删除',
                    actionText: '',
                    onAction: (): void => {
                    }
                  })
                }
              } else {
                ForEach(this.recent, (rec: SessionRecord) => {
                  ListItem() {
                    this.recentRow(rec)
                  }
                }, (rec: SessionRecord) => rec.session_id)
              }
            }
            .width('100%')
            .height('100%')
            .padding({ left: 8, right: 8 })
            .edgeEffect(EdgeEffect.Spring)
          }
          .tabBar(this.tabTitle('最近连接', 0))

          TabContent() {
            List({ space: 0 }) {
              if (this.favorites().length === 0) {
                ListItem() {
                  EmptyHint({
                    icon: '★',
                    title: '还没有收藏',
                    message: '在「全部」里点击星标即可收藏常用设备',
                    actionText: '',
                    onAction: (): void => {
                    }
                  })
                }
              } else {
                ForEach(this.favorites(), (p: Peer) => {
                  ListItem() {
                    this.peerRow(p)
                  }
                }, (p: Peer) => p.peer_id)
              }
            }
            .width('100%')
            .height('100%')
            .padding({ left: 8, right: 8 })
            .edgeEffect(EdgeEffect.Spring)
          }
          .tabBar(this.tabTitle('收藏', 1))

          TabContent() {
            List({ space: 0 }) {
              if (this.buckets.length === 0) {
                ListItem() {
                  EmptyHint({
                    icon: '📇',
                    title: '暂无分组',
                    message: '添加对端后可在「全部」中查看；点「多选 → 移动分组」可新建分组',
                    actionText: '',
                    onAction: (): void => {
                    }
                  })
                }
              } else {
                ForEach(this.buckets, (b: GroupBucket) => {
                  ListItem() {
                    Column() {
                      Text(`${b.name}（${b.peers.length}）`)
                        .fontSize(13)
                        .fontColor('#8FA3BF')
                        .margin({ top: 6, bottom: 6 })
                        .width('100%')
                      ForEach(b.peers, (p: Peer) => {
                        this.peerRow(p)
                      }, (p: Peer) => p.peer_id)
                    }
                    .width('100%')
                  }
                }, (b: GroupBucket) => `${b.id}`)
              }
            }
            .width('100%')
            .height('100%')
            .padding({ left: 8, right: 8 })
            .edgeEffect(EdgeEffect.Spring)
          }
          .tabBar(this.tabTitle('分组', 2))

          TabContent() {
            List({ space: 0 }) {
              if (this.peers.length === 0) {
                ListItem() {
                  EmptyHint({
                    icon: '📇',
                    title: '地址簿为空',
                    message: '输入对端 ID 即可添加',
                    actionText: '',
                    onAction: (): void => {
                    }
                  })
                }
              } else {
                ForEach(this.peers, (p: Peer) => {
                  ListItem() {
                    this.peerRow(p)
                  }
                }, (p: Peer) => p.peer_id)
              }
            }
            .width('100%')
            .height('100%')
            .padding({ left: 8, right: 8 })
            .edgeEffect(EdgeEffect.Spring)
          }
          .tabBar(this.tabTitle('全部', 3))
        }
        .width('100%')
        .layoutWeight(1)
        .barBackgroundColor('#0B1F3A')
        .onChange((i: number) => {
          this.addrTab = i;
        })

        if (this.multiSelect) {
          this.batchBar()
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor('#0B1F3A')

      if (this.editOpen) {
        this.aliasEditor()
      }
      if (this.groupOpen) {
        this.groupPicker()
      }
      if (this.confirmOpen) {
        this.deleteConfirm()
      }
    }
    .width('100%')
    .height('100%')
  }
}
