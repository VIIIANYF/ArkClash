import { EmptyAction, IllustratedEmpty } from '../../components/IllustratedEmpty';

export type ProxyEmptyKind = 'noProfile' | 'coreIdle' | 'noMatch' | 'failed' | 'noGroups';

/** 代理页没有分组可列时的占位。 */
@ComponentV2
export struct ProxyEmpty {
  @Param kind: ProxyEmptyKind = 'noGroups';
  @Param motion: boolean = true;
  @Param available: boolean = true;
  @Event onProfiles: () => void = (): void => {};
  @Event onStart: () => void = (): void => {};
  @Event onRetry: () => void = (): void => {};

  private heading(): ResourceStr {
    switch (this.kind) {
      case 'noProfile': return $r('app.string.home_no_profile');
      case 'coreIdle': return $r('app.string.proxy_core_idle');
      case 'noMatch': return $r('app.string.proxy_search_empty');
      case 'failed': return $r('app.string.proxy_read_failed');
      default: return $r('app.string.proxy_groups_empty');
    }
  }

  private hint(): ResourceStr {
    switch (this.kind) {
      case 'noProfile': return $r('app.string.proxy_no_profile_hint');
      case 'coreIdle': return $r('app.string.proxy_core_idle_hint');
      case 'noMatch': return $r('app.string.proxy_search_empty_hint');
      case 'failed': return $r('app.string.proxy_read_failed_hint');
      default: return $r('app.string.proxy_groups_empty_hint');
    }
  }

  @Builder
  private Actions() {
    if (this.kind === 'coreIdle') {
      EmptyAction({ icon: $r('sys.symbol.power'), label: $r('app.string.proxy_start_core'), primary: true,
        motion: this.motion, available: this.available, onPress: (): void => this.onStart() })
    } else if (this.kind === 'failed') {
      EmptyAction({ icon: $r('sys.symbol.arrow_clockwise'), label: $r('app.string.proxy_retry'), primary: true,
        motion: this.motion, available: this.available, onPress: (): void => this.onRetry() })
    } else {
      EmptyAction({ icon: $r('sys.symbol.doc_text'), label: $r('app.string.proxy_open_profiles'), primary: true,
        motion: this.motion, available: this.available, onPress: (): void => this.onProfiles() })
    }
  }

  build() {
    IllustratedEmpty({
      kind: this.kind === 'noMatch' ? 'noMatch' : this.kind === 'failed' ? 'failed' : 'empty',
      motion: this.motion, heading: this.heading(), hint: this.hint(),
      actions: (): void => this.Actions()
    })
  }
}
