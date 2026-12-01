/**
 * 地址簿（FR-04）。
 *
 * 数据来源刻意分成两路，不要合并：
 *   · **peer 表**（IStoreService）—— 用户手工维护的"通讯录"，带别名、分组、收藏；
 *   · **session_record**（IAuditService.querySessions）—— 实际发生过的连接。
 *   两者含义不同：地址簿里没连过的条目不该出现在"最近连接"里，
 *   反过来最近连接也可能来自一次没保存的临时 ID。混在一起会让用户
 *   误以为"删掉一条就能抹掉连接历史"，进而对留痕合规性产生误解。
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

function displayName(p: Peer): string {
  if (p.alias !== null && p.alias.length > 0) {
    return p.alias;
  }
  if (p.hostname !== null && p.hostname.length > 0) {
    return p.hostname;
  }
  return p.peer_id;
}

function subtitle(p: Peer): string {
  const parts: string[] = [];
  if (p.platform !== null && p.platform.length > 0) {
    parts.push(p.platform);
  }
  if (p.username !== null && p.username.length > 0) {
    parts.push(p.username);
  }
  if (p.last_connected_at !== null && p.last_connected_at > 0) {
    parts.push(`最近 ${relativeTime(ServiceLocator.nowMs(), p.last_connected_at)}`);
  }
  return parts.join(' · ');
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
      const p: Peer = {
        peer_id: id,
        alias: null,
        hostname: null,
        platform: null,
        username: null,
        password_enc: null,
        pwd_iv: null,
        group_id: null,
        is_fav: 0,
        last_connected_at: null,
        created_at: ServiceLocator.nowMs()
      };
      await ServiceLocator.store().upsertPeer(p);
      this.newPeerId = '';
      promptAction.showToast({ message: '已加入地址簿', duration: 1500 });
      this.reload();
    } catch (e) {
      promptAction.showToast({ message: toAppError(e).message, duration: 2500 });
    }
  }

  private async toggleFav(p: Peer): Promise<void> {
    try {
      const next: Peer = {
        peer_id: p.peer_id,
        alias: p.alias,
        hostname: p.hostname,
        platform: p.platform,
        username: p.username,
        password_enc: p.password_enc,
        pwd_iv: p.pwd_iv,
        group_id: p.group_id,
        is_fav: p.is_fav === 1 ? 0 : 1,
        last_connected_at: p.last_connected_at,
        created_at: p.created_at
      };
      await ServiceLocator.store().upsertPeer(next);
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

  @Builder
  peerRow(p: Peer) {
    Row() {
      Column() {
        Text(displayName(p))
          .fontSize(14)
          .fontColor('#E6EDF7')
        Text(p.peer_id)
          .fontSize(11)
          .fontColor('#8FA3BF')
          .fontFamily('monospace')
          .margin({ top: 2 })
        if (subtitle(p).length > 0) {
          Text(subtitle(p))
            .fontSize(11)
            .fontColor('#8FA3BF')
            .margin({ top: 2 })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Button(p.is_fav === 1 ? '★' : '☆')
        .fontSize(16)
        .height(30)
        .width(40)
        .backgroundColor('#12294A')
        .fontColor(p.is_fav === 1 ? '#E8A33D' : '#8FA3BF')
        .onClick(() => {
          this.toggleFav(p);
        })

      Button('连接')
        .fontSize(12)
        .height(30)
        .margin({ left: 6 })
        .backgroundColor('#1B6BFF')
        .onClick(() => {
          this.connect(p.peer_id);
        })
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .borderRadius(10)
    .backgroundColor('#12294A')
    .margin({ bottom: 8 })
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

  build() {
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
                  message: '添加对端后可在「全部」中查看；分组由服务端/本地分组表维护',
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
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#0B1F3A')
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
}
