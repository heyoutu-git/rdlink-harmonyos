/**
 * 快捷键定义（FR-03-11 快捷键功能）。
 *
 * 纯数据模块：只描述「要发什么」，不碰服务 —— 发送动作由 SessionPage 解释，
 * 统一走 **sendCombo 组合键通道**：修饰键随事件 modifiers 字段下发
 * （官方同款语义），主键 down+up 两条。
 *
 * ⚠️ 主键/修饰键的 name 必须逐个对照核心 input.rs `control_key_enum` 的
 * match 表（backspace/enter/esc/tab/delete/home/end/pageup/pagedown/
 * up/down/left/right/ctrl/alt/shift/win/capslock/f1..f12/**printscreen**）；
 * 不在表里的名字会被核心静默丢弃（on_combo 返回 false），表现为"按了没反应"。
 *
 * 为什么字母主键不能走 Unicode 字面字符（旧方案已弃用）：桌面端 Legacy 的
 * `process_chr` 在事件**不带 modifiers** 时走字面键入（KEYEVENTF_UNICODE
 * 不叠加已按住的 Ctrl），Ctrl+V 只会打出 "v"；带 modifiers 才走真实
 * VK 组合键路径（2026-09-26 真机实证后改版）。
 */

export interface ShortcutDef {
  /** 显示名（也是快捷键面板按钮文案） */
  name: string;
  /** 修饰键 ControlKey 名，按下顺序 = 数组顺序，释放按相反顺序 */
  mods: string[];
  /** 主键：单字母 = Unicode 字面字符；其余 = ControlKey 名 */
  key: string;
}

/**
 * 快捷键全集（快捷键面板唯一数据源；控制条不单设常显快捷行，避免与面板重复）。
 */
export const SHORTCUTS: ShortcutDef[] = [
  { name: 'Esc', mods: [], key: 'esc' },
  { name: 'Ctrl+Alt+Del', mods: ['ctrl', 'alt'], key: 'delete' },
  { name: 'Ctrl+Shift+Esc', mods: ['ctrl', 'shift'], key: 'esc' },
  { name: 'Alt+Tab', mods: ['alt'], key: 'tab' },
  { name: 'Ctrl+C', mods: ['ctrl'], key: 'c' },
  { name: 'Ctrl+V', mods: ['ctrl'], key: 'v' },
  // ── 编辑 ──
  { name: 'Ctrl+X', mods: ['ctrl'], key: 'x' },
  { name: 'Ctrl+A', mods: ['ctrl'], key: 'a' },
  { name: 'Ctrl+Z', mods: ['ctrl'], key: 'z' },
  { name: 'Ctrl+Y', mods: ['ctrl'], key: 'y' },
  { name: 'Ctrl+S', mods: ['ctrl'], key: 's' },
  { name: 'Ctrl+F', mods: ['ctrl'], key: 'f' },
  { name: 'Ctrl+P', mods: ['ctrl'], key: 'p' },
  { name: 'Ctrl+N', mods: ['ctrl'], key: 'n' },
  { name: 'Ctrl+W', mods: ['ctrl'], key: 'w' },
  // ── 窗口 / 系统 ──
  { name: 'Alt+F4', mods: ['alt'], key: 'f4' },
  // PrintScreen：协议有 ControlKey::Snapshot(57)、服务端 input_service.rs 有
  // (Snapshot, Key::Snapshot) 映射，但核心 control_key_enum 原本漏了 "printscreen"
  // 这一行 → 报文在手机侧就被丢掉（2026-09-28 核心侧已补，这里补 UI 入口）。
  // ⚠️ 服务端最终靠 Enigo 发 VK_SNAPSHOT；Windows 上 SendInput 模拟 PrintScreen
  //    有可能不生效，真机以"按了没反应"为准来判定。
  { name: 'PrintScreen', mods: [], key: 'printscreen' },
  { name: 'Win', mods: [], key: 'win' },
  { name: 'Win+D', mods: ['win'], key: 'd' },
  // ── 窗口布局（0.4.66 悬浮窗控工具条与面板共用；win/up/down/left/right 均在
  //    核心 control_key_enum 表内）──
  { name: 'Win+↑最大化', mods: ['win'], key: 'up' },
  { name: 'Win+↓最小化', mods: ['win'], key: 'down' },
  { name: 'Win+←贴左', mods: ['win'], key: 'left' },
  { name: 'Win+→贴右', mods: ['win'], key: 'right' },
  { name: 'Ctrl+Esc', mods: ['ctrl'], key: 'esc' },
  // ── 导航 / 编辑键 ──
  // Enter：协议有 ControlKey::Return(27)，核心 control_key_enum 一直有 "enter" 映射，
  // 缺的只是这个 UI 入口（2026-09-28 补）。对话框确定/提交全靠它。
  { name: 'Enter', mods: [], key: 'enter' },
  { name: 'Tab', mods: [], key: 'tab' },
  { name: 'Del', mods: [], key: 'delete' },
  { name: 'Home', mods: [], key: 'home' },
  { name: 'End', mods: [], key: 'end' },
  { name: 'PgUp', mods: [], key: 'pageup' },
  { name: 'PgDn', mods: [], key: 'pagedown' },
  { name: '↑', mods: [], key: 'up' },
  { name: '↓', mods: [], key: 'down' },
  { name: '←', mods: [], key: 'left' },
  { name: '→', mods: [], key: 'right' },
  // ── 功能键 ──
  { name: 'F1', mods: [], key: 'f1' },
  { name: 'F2', mods: [], key: 'f2' },
  { name: 'F3', mods: [], key: 'f3' },
  { name: 'F4', mods: [], key: 'f4' },
  { name: 'F5', mods: [], key: 'f5' },
  { name: 'F6', mods: [], key: 'f6' },
  { name: 'F7', mods: [], key: 'f7' },
  { name: 'F8', mods: [], key: 'f8' },
  { name: 'F9', mods: [], key: 'f9' },
  { name: 'F10', mods: [], key: 'f10' },
  { name: 'F11', mods: [], key: 'f11' },
  { name: 'F12', mods: [], key: 'f12' }
];
