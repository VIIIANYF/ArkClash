// 抽屉退出时窗口可能已失效，提示失败不能让已完成的选点或保存操作走进失败分支。
export function showProxyToast(ui: UIContext, message: ResourceStr): void {
  try {
    ui.getPromptAction().showToast({ message: message });
  } catch (_error) {
    return;
  }
}

/** ProxyBrowser、ProxyTestSession 给出的提示代号对应的文案；代理页和首页节点抽屉共用。 */
export function proxyNoticeLabel(notice: string): Resource {
  switch (notice) {
    case 'tailscale-running': return $r('app.string.proxy_tailscale_running');
    case 'tailscale-pending': return $r('app.string.proxy_tailscale_pending');
    case 'tailscale-key-configured': return $r('app.string.proxy_tailscale_key_configured');
    case 'tailscale-needs-approval': return $r('app.string.proxy_tailscale_needs_approval');
    case 'tailscale-stale': return $r('app.string.proxy_save_err_stale');
    case 'tailscale-failed': return $r('app.string.proxy_tailscale_failed');
    case 'offline': return $r('app.string.proxy_toast_test_offline');
    case 'tested': return $r('app.string.proxy_toast_tested');
    case 'savedForConnect': return $r('app.string.proxy_toast_on_connect');
    case 'savedForRule': return $r('app.string.proxy_toast_on_rule');
    case 'pinned': return $r('app.string.proxy_toast_pinned');
    case 'unpinned': return $r('app.string.proxy_toast_unpinned');
    case 'unresolved': return $r('app.string.proxy_leaf_unresolved');
    case 'unsupported': return $r('app.string.proxy_group_unselectable');
    case 'notAddressable': return $r('app.string.proxy_node_not_addressable');
    case 'hostUnknown': return $r('app.string.proxy_host_unknown');
    case 'capacity': return $r('app.string.proxy_test_capacity');
    case 'noConclusion': return $r('app.string.proxy_test_no_conclusion');
    case 'cleanupFailed': return $r('app.string.proxy_cleanup_failed');
    case 'inconsistent': return $r('app.string.proxy_selection_inconsistent');
    case 'selectionFailed': return $r('app.string.proxy_selection_failed');
    case 'filtered': return $r('app.string.proxy_locate_filtered');
    default: return $r('app.string.proxy_not_ready');
  }
}
