import { ToolRoute } from './ToolRoutes';

export interface ToolSearchItem {
  id: string;
  title: Resource;
  section: Resource;
  route: ToolRoute;
  icon: Resource;
  /** 供大小写无关子串匹配的中文与英文关键词。 */
  keywords: string[];
}

export interface ToolHighlightSegment {
  text: string;
  highlighted: boolean;
}

/**
 * 工具一级页「搜索设置」索引，与工具 v3 设计稿对齐，命中后直接跳进对应二级页。
 */
export function buildToolSearchIndex(): ToolSearchItem[] {
  return [
    {
      id: 'auto_connect', title: $r('app.string.tools_search_item_auto_connect'), section: $r('app.string.tools_run'),
      route: ToolRoute.Run, icon: $r('sys.symbol.play_circle'),
      keywords: ['打开应用时连接', '自动连接', '启动连接', 'auto connect', 'startup']
    },
    {
      id: 'background_keep', title: $r('app.string.tools_search_item_background_keep'), section: $r('app.string.tools_run'),
      route: ToolRoute.Run, icon: $r('sys.symbol.play_circle'),
      keywords: ['后台保活', '后台保持连接', '保活', '保活方式', '通知', '音频', '定位', '画中画',
        'background keep', 'keepalive', 'audio', 'location', 'pip']
    },
    {
      id: 'trusted_wifi', title: $r('app.string.tools_search_item_trusted_wifi'), section: $r('app.string.tools_run'),
      route: ToolRoute.Run, icon: $r('sys.symbol.play_circle'),
      keywords: ['信任的 Wi-Fi', '信任WiFi', '按需运行', 'trusted wifi', 'on demand']
    },
    {
      id: 'notification_speed', title: $r('app.string.run_speed'), section: $r('app.string.tools_run'),
      route: ToolRoute.Run, icon: $r('sys.symbol.play_circle'),
      keywords: ['网速', '实时速率', '上传', '下载', '上行', '下行', '通知栏', '实况窗', 'speed', 'upload', 'download']
    },
    {
      id: 'live_window', title: $r('app.string.tools_search_item_live_window'), section: $r('app.string.tools_run'),
      route: ToolRoute.Run, icon: $r('sys.symbol.play_circle'),
      keywords: ['实况窗', '通知栏', 'live window', 'notification']
    },
    {
      id: 'whitelist', title: $r('app.string.tools_search_item_whitelist'), section: $r('app.string.access_control_title'),
      route: ToolRoute.AccessControl, icon: $r('sys.symbol.checkmark_shield'),
      keywords: ['白名单', '黑名单', '分应用代理', '访问控制', 'whitelist', 'blacklist', 'access control']
    },
    {
      id: 'lan_allow', title: $r('app.string.tools_search_item_lan_allow'), section: $r('app.string.tools_lan_sharing'),
      route: ToolRoute.LanSharing, icon: $r('sys.symbol.nearby_devices'),
      keywords: ['局域网连接', '局域网共享', 'allow-lan', 'lan sharing']
    },
    {
      id: 'lan_port', title: $r('app.string.tools_search_item_port'), section: $r('app.string.tools_lan_sharing'),
      route: ToolRoute.LanSharing, icon: $r('sys.symbol.nearby_devices'),
      keywords: ['端口', '混合端口', 'mixed-port', 'port', '7890']
    },
    {
      id: 'lan_auth', title: $r('app.string.tools_search_item_auth'), section: $r('app.string.tools_lan_sharing'),
      route: ToolRoute.LanSharing, icon: $r('sys.symbol.nearby_devices'),
      keywords: ['认证', '用户名', '密码', 'authentication', 'auth']
    },
    {
      id: 'theme_mode', title: $r('app.string.tools_search_item_display_mode'), section: $r('app.string.tools_theme'),
      route: ToolRoute.Theme, icon: $r('sys.symbol.paintpalette'),
      keywords: ['显示模式', '深色', '浅色', '暗黑', '纯黑', 'dark mode', 'light mode', 'theme']
    },
    {
      id: 'theme_color', title: $r('app.string.tools_search_item_accent_color'), section: $r('app.string.tools_theme'),
      route: ToolRoute.Theme, icon: $r('sys.symbol.paintpalette'),
      keywords: ['主题色', '配色风格', '颜色', 'accent color', 'palette']
    },
    {
      id: 'theme_font', title: $r('app.string.tools_search_item_font_size'), section: $r('app.string.tools_theme'),
      route: ToolRoute.Theme, icon: $r('sys.symbol.paintpalette'),
      keywords: ['文字大小', '字体', '字号', 'font', 'text size']
    },
    {
      id: 'theme_glass', title: $r('app.string.tools_search_item_glass'), section: $r('app.string.tools_theme'),
      route: ToolRoute.Theme, icon: $r('sys.symbol.paintpalette'),
      keywords: ['沉浸光感', '导航栏', '悬浮', '材质', 'glass', 'floating bar']
    },
    {
      id: 'theme_app_icon', title: $r('app.string.tools_search_item_app_icon'), section: $r('app.string.tools_theme'),
      route: ToolRoute.Theme, icon: $r('sys.symbol.paintpalette'),
      keywords: ['应用图标', '桌面图标', '换图标', '背景颜色', '图标背景', '色板', '原配', '跟随主题', '自选', '默认', '羊毛毡', '立体剪纸', '金边珐琅', '极简扁平', '像素风', '鬼脸版', '搞怪',
        'app icon', 'launcher icon', 'alternate icon', 'background color', 'palette', 'match theme', 'felt', 'paper', 'enamel', 'flat', 'pixel', 'goofy']
    },
    {
      id: 'added_rules', title: $r('app.string.added_rules_title'), section: $r('app.string.tools_group_rules'),
      route: ToolRoute.AddedRules, icon: $r('sys.symbol.route'),
      keywords: ['附加规则', '自定义规则', '规则', 'added rules', 'rules']
    },
    {
      id: 'rule_test', title: $r('app.string.tools_rule_test'), section: $r('app.string.tools_group_rules'),
      route: ToolRoute.RuleTest, icon: $r('sys.symbol.scope'),
      keywords: ['规则测试', '分流测试', 'rule test', 'probe']
    },
    {
      id: 'rule_sets', title: $r('app.string.rule_set_title'), section: $r('app.string.tools_extensions'),
      route: ToolRoute.RuleSets, icon: $r('sys.symbol.square_stack_3d'),
      keywords: ['规则集', 'rule-set', 'rule sets']
    },
    {
      id: 'local_proxies', title: $r('app.string.local_proxy_title'), section: $r('app.string.tools_extensions'),
      route: ToolRoute.LocalProxies, icon: $r('sys.symbol.square_stack_3d'),
      keywords: ['本地节点', '自定义代理', 'local proxies', 'nodes']
    },
    {
      id: 'proxy_filters', title: $r('app.string.proxy_filters_title'), section: $r('app.string.tools_extensions'),
      route: ToolRoute.ProxyFilters, icon: $r('sys.symbol.square_stack_3d'),
      keywords: ['代理过滤器', '筛选预设', 'proxy filters', 'regex']
    },
    {
      id: 'scripts', title: $r('app.string.script_title'), section: $r('app.string.tools_extensions'),
      route: ToolRoute.Scripts, icon: $r('sys.symbol.square_stack_3d'),
      keywords: ['脚本', '覆写脚本', 'scripts', 'javascript']
    },
    {
      id: 'icon_sets', title: $r('app.string.icon_sets_title'), section: $r('app.string.tools_extensions'),
      route: ToolRoute.IconSets, icon: $r('sys.symbol.square_stack_3d'),
      keywords: ['图标库', '图标集', 'icon sets', 'icons']
    },
    {
      id: 'net_ipv6', title: $r('app.string.tools_search_item_ipv6'), section: $r('app.string.network_title'),
      route: ToolRoute.Network, icon: $r('sys.symbol.wifi'),
      keywords: ['IPv6', '绕过私有地址', 'ipv6', 'bypass private']
    },
    {
      id: 'net_hijack', title: $r('app.string.tools_search_item_dns_hijack'), section: $r('app.string.network_title'),
      route: ToolRoute.Network, icon: $r('sys.symbol.wifi'),
      keywords: ['DNS 劫持', 'dns hijack', 'hijack']
    },
    {
      id: 'net_mtu', title: $r('app.string.tools_search_item_mtu'), section: $r('app.string.network_title'),
      route: ToolRoute.Network, icon: $r('sys.symbol.wifi'),
      keywords: ['MTU', '路由地址', '排除路由', 'mtu', 'route']
    },
    {
      id: 'net_stack', title: $r('app.string.tools_search_item_stack'), section: $r('app.string.network_title'),
      route: ToolRoute.Network, icon: $r('sys.symbol.wifi'),
      keywords: ['栈模式', '协议栈', 'gVisor', 'Mips', 'mipstack', 'TUN', 'stack', 'tun']
    },
    {
      id: 'dns_fakeip', title: $r('app.string.tools_search_item_fakeip'), section: $r('app.string.tools_dns_settings'),
      route: ToolRoute.DnsOverrides, icon: $r('sys.symbol.wifi_router'),
      keywords: ['Fake-IP', '解析模式', 'DNS 覆写', '上游', '回退', 'fake-ip', 'dns', 'nameserver']
    },
    {
      id: 'dns_hosts', title: $r('app.string.tools_search_item_hosts'), section: $r('app.string.tools_dns_settings'),
      route: ToolRoute.DnsOverrides, icon: $r('sys.symbol.wifi_router'),
      keywords: ['Hosts', 'hosts', '域名映射']
    },
    {
      id: 'speed_url', title: $r('app.string.tools_search_item_test_url'), section: $r('app.string.tools_speed_sub'),
      route: ToolRoute.SpeedSubscription, icon: $r('sys.symbol.gauge_with_dots_needle_33percent'),
      keywords: ['测速链接', '延迟测试', 'test url', 'latency']
    },
    {
      id: 'speed_timeout', title: $r('app.string.tools_search_item_test_timeout'), section: $r('app.string.tools_speed_sub'),
      route: ToolRoute.SpeedSubscription, icon: $r('sys.symbol.gauge_with_dots_needle_33percent'),
      keywords: ['测速超时', '超时', '统一延迟', '断开旧连接', 'timeout', 'unified delay']
    },
    {
      id: 'sub_ua', title: $r('app.string.tools_search_item_ua'), section: $r('app.string.tools_speed_sub'),
      route: ToolRoute.SpeedSubscription, icon: $r('sys.symbol.gauge_with_dots_needle_33percent'),
      keywords: ['User-Agent', 'UA', '订阅', 'user-agent', 'subscription']
    },
    {
      id: 'sub_auto', title: $r('app.string.tools_search_item_sub_auto'), section: $r('app.string.tools_speed_sub'),
      route: ToolRoute.SpeedSubscription, icon: $r('sys.symbol.gauge_with_dots_needle_33percent'),
      keywords: ['订阅自动更新', '校验 TLS 证书', 'auto update', 'tls']
    },
    {
      id: 'kernel_log_level', title: $r('app.string.tools_search_item_log_level'), section: $r('app.string.tools_kernel_resources'),
      route: ToolRoute.KernelResources, icon: $r('sys.symbol.memory_module'),
      keywords: ['日志等级', '内核日志', 'log level', 'debug']
    },
    {
      id: 'kernel_capture_log', title: $r('app.string.tools_search_item_capture_log'), section: $r('app.string.tools_kernel_resources'),
      route: ToolRoute.KernelResources, icon: $r('sys.symbol.memory_module'),
      keywords: ['记录日志', '日志捕获', 'capture logs', 'logs']
    },
    {
      id: 'kernel_controller', title: $r('app.string.tools_search_item_controller'), section: $r('app.string.tools_kernel_resources'),
      route: ToolRoute.KernelResources, icon: $r('sys.symbol.memory_module'),
      keywords: ['外部控制器', '面板', '从配置读取', 'external controller', 'external-controller', '9090']
    },
    {
      id: 'kernel_geo', title: $r('app.string.tools_search_item_geo'), section: $r('app.string.tools_kernel_resources'),
      route: ToolRoute.KernelResources, icon: $r('sys.symbol.memory_module'),
      keywords: ['Geo 数据', 'GeoIP', 'GeoSite', 'MMDB', 'ASN', '代理集合', '规则集合', 'geo', 'providers']
    },
    {
      id: 'kernel_diag', title: $r('app.string.tools_search_item_export_diag'), section: $r('app.string.tools_kernel_resources'),
      route: ToolRoute.KernelResources, icon: $r('sys.symbol.memory_module'),
      keywords: ['导出诊断', '运行事件', 'diagnostics', 'export']
    },
    {
      id: 'backup_webdav', title: $r('app.string.tools_search_item_webdav'), section: $r('app.string.backup_title'),
      route: ToolRoute.Backup, icon: $r('sys.symbol.cloud'),
      keywords: ['WebDAV', '备份与恢复', '华为云空间', '导出到文件', 'webdav', 'backup', 'restore', 'cloud']
    },
    {
      id: 'about_update', title: $r('app.string.tools_search_item_auto_update'), section: $r('app.string.tools_about'),
      route: ToolRoute.About, icon: $r('sys.symbol.info_circle'),
      keywords: ['自动检查更新', '更新通道', '检查更新', '关于', 'update', 'channel', 'about']
    }
  ];
}

export function filterToolSearchItems(items: ToolSearchItem[], query: string,
  titleOf: (item: ToolSearchItem) => string, sectionOf: (item: ToolSearchItem) => string): ToolSearchItem[] {
  const needle = query.trim().toLowerCase();
  if (needle === '') {
    return [];
  }
  return items.filter((item: ToolSearchItem): boolean => {
    if (titleOf(item).toLowerCase().includes(needle) || sectionOf(item).toLowerCase().includes(needle)) {
      return true;
    }
    return item.keywords.some((keyword: string): boolean => keyword.toLowerCase().includes(needle));
  });
}

export function splitToolHighlight(text: string, query: string): ToolHighlightSegment[] {
  const needle = query.trim().toLowerCase();
  if (needle === '' || text === '') {
    return [{ text: text, highlighted: false }];
  }
  const index = text.toLowerCase().indexOf(needle);
  if (index < 0) {
    return [{ text: text, highlighted: false }];
  }
  const result: ToolHighlightSegment[] = [];
  if (index > 0) {
    result.push({ text: text.slice(0, index), highlighted: false });
  }
  result.push({ text: text.slice(index, index + needle.length), highlighted: true });
  if (index + needle.length < text.length) {
    result.push({ text: text.slice(index + needle.length), highlighted: false });
  }
  return result;
}
