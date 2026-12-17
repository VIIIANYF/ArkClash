import { LengthMetrics } from '@kit.ArkUI';
import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import { KeyedListSource } from '../../components/KeyedListSource';
import {
  ENTER_OFFSET, enterMotion, NoteCard, PrimaryButton, SecondaryButton, sectionTransition, SHEET_CARD_RADIUS
} from '../../components/SheetParts';
import { SymbolIcon } from '../../components/SymbolIcon';
import { HEADER_ACTION, PAGE_GUTTER } from '../../components/Theme';
import { hostOf } from '../../shared/profiles/Download';
import { describeError } from './ProfileErrors';
import { ProfileItem, ProfileStore } from './Profiles';

export interface ProfileSortRowItem {
  readonly key: string;
  readonly item: ProfileItem;
}

/** 返回将下标 from 移动到 to 后的新列表；下标越界或未变化时原样返回原引用。 */
export function profileSortMove<T>(items: T[], from: number, to: number): T[] {
  if (from < 0 || to < 0 || from >= items.length || to >= items.length || from === to) {
    return items;
  }
  const next = items.slice();
  const moved = next.splice(from, 1)[0];
  next.splice(to, 0, moved);
  return next;
}

/** 比较当前顺序与打开抽屉时的初始顺序是否发生变化。 */
export function profileSortDirty(initialIds: string[], currentIds: string[]): boolean {
  if (initialIds.length !== currentIds.length) {
    return true;
  }
  for (let index = 0; index < initialIds.length; index++) {
    if (initialIds[index] !== currentIds[index]) {
      return true;
    }
  }
  return false;
}

/**
 * 配置排序抽屉：固定标题与底部保存栏，中间列表经 KeyedListSource.moveQuietly
 * 静默同步拖拽结果，避免全量重载造成的跳动，并支持未保存修改的内联放弃确认。
 */
@ComponentV2
export struct ProfileSortSheet {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require store: ProfileStore;
  @Param motion: boolean = true;
  @Param compact: boolean = false;
  @Param discardRequested: boolean = false;
  @Event onDirtyChange: (dirty: boolean) => void = (_dirty: boolean): void => {};
  @Event onSavingChange: (saving: boolean) => void = (_saving: boolean): void => {};
  @Event onResume: () => void = (): void => {};
  @Event onDiscard: () => void = (): void => {};
  @Event onSaved: () => void = (): void => {};
  @Event onCancel: () => void = (): void => {};
  @Local private entered: boolean = false;
  @Local private saving: boolean = false;
  @Local private dirty: boolean = false;
  @Local private issue: ResourceStr = '';
  private initialIds: string[] = [];
  private order: ProfileSortRowItem[] = [];
  private rows: KeyedListSource<ProfileSortRowItem> = new KeyedListSource<ProfileSortRowItem>();
  private visible: boolean = false;

  aboutToAppear(): void {
    this.visible = true;
    this.entered = !this.motion;
    this.order = this.store.items.map((item: ProfileItem): ProfileSortRowItem => ({ key: item.id, item: item }));
    this.initialIds = this.order.map((row: ProfileSortRowItem): string => row.key);
    this.rows.replace(this.order);
    this.syncDirty();
  }

  aboutToDisappear(): void {
    this.visible = false;
  }

  private syncDirty(): void {
    const nextDirty = profileSortDirty(this.initialIds, this.order.map((row: ProfileSortRowItem): string => row.key));
    if (this.dirty !== nextDirty) {
      this.dirty = nextDirty;
      this.onDirtyChange(nextDirty);
    }
  }

  private move(from: number, to: number): void {
    if (this.saving) {
      return;
    }
    const next = profileSortMove<ProfileSortRowItem>(this.order, from, to);
    if (next === this.order) {
      return;
    }
    // List 拖拽已完成视觉移位，只静默同步数据源，不触发全量重载。
    this.order = next;
    this.rows.moveQuietly(from, to);
    if (this.issue !== '') {
      this.issue = '';
    }
    if (this.discardRequested) {
      this.onResume();
    }
    this.syncDirty();
  }

  private async save(): Promise<void> {
    if (this.saving) {
      return;
    }
    if (!this.dirty) {
      this.onSaved();
      return;
    }
    this.issue = '';
    this.saving = true;
    this.onSavingChange(true);
    const failure = await this.store.reorder(this.order.map((row: ProfileSortRowItem): string => row.key));
    this.saving = false;
    this.onSavingChange(false);
    if (!this.visible) {
      return;
    }
    if (failure === undefined) {
      this.dirty = false;
      this.onDirtyChange(false);
      this.onSaved();
    } else {
      this.issue = describeError(failure);
    }
  }

  @Builder
  Header() {
    Row({ space: 12 }) {
      Column({ space: 2 }) {
        Text($r('app.string.profile_sort'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(20)
          .lineHeight(26)
          .fontWeight(600)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text($r('app.string.profile_sort_hint'))
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(13)
          .lineHeight(18)
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Button({ type: ButtonType.Circle }) {
        SymbolIcon({ symbol: $r('sys.symbol.xmark'), iconSize: 20, iconColor: $r('sys.color.icon_primary') })
      }
      .attributeModifier(HEADER_ACTION)
      .systemMaterial(this.appStyle.headerMaterial())
      .accessibilityText($r('app.string.action_close'))
      .enabled(!this.saving)
      .onClick((): void => this.onCancel())
    }
    .width('100%')
  }

  @Builder
  Actions() {
    // 两套操作叠在同一格里交替出现，避免切换时先撑出两份高度。
    Stack({ alignContent: Alignment.Bottom }) {
      if (this.discardRequested) {
        Column({ space: 12 }) {
          NoteCard({ icon: $r('sys.symbol.exclamationmark_circle'), text: $r('app.string.profile_unsaved_message') })
          Row({ space: 10 }) {
            SecondaryButton({ label: $r('app.string.profile_keep_editing'), onPress: (): void => this.onResume() })
              .layoutWeight(1)
            SecondaryButton({
              label: $r('app.string.profile_discard'),
              danger: true,
              onPress: (): void => this.onDiscard()
            })
              .layoutWeight(1)
          }
          .width('100%')
        }
        .width('100%')
        .transition(sectionTransition(this.motion))
      } else {
        Column() {
          PrimaryButton({
            label: $r('app.string.action_save'),
            busy: this.saving,
            available: this.dirty,
            onPress: (): void => { this.save(); }
          })
        }
        .width('100%')
        .transition(sectionTransition(this.motion))
      }
    }
    .width('100%')
  }

  @Builder
  SortList() {
    List({ space: 8 }) {
      LazyForEach(this.rows, (row: ProfileSortRowItem) => {
        ListItem() {
          ProfileSortRow({
            item: row.item,
            active: this.store.selectedId() === row.key
          })
        }
        // 圆角、底色与裁切挂在 ListItem 自身，让原生 onMove 浮起投影沿圆角绘制，避免透明四角透出矩形底影。
        .backgroundColor(this.appStyle.palette.cardBackground)
        .borderRadius(SHEET_CARD_RADIUS)
        .clip(true)
      }, (row: ProfileSortRowItem): string => row.key)
        .onMove((from: number, to: number): void => this.move(from, to))
    }
    .width('100%')
    .height(this.compact ? undefined : '100%')
    // ListItem 保持卡片自身宽，避免系统拖拽高亮溢出到左右留白；用 BOUNDARY 裁剪边界防止放大被 padding 裁切。
    .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER })
    .clipContent(ContentClipMode.BOUNDARY)
    .clip(false)
    .enabled(!this.saving)
    .scrollBar(BarState.Off)
    .edgeEffect(this.compact ? EdgeEffect.None : EdgeEffect.Spring)
    .cachedCount(2, true)
    .fadingEdge(!this.compact, { fadingEdgeLength: LengthMetrics.vp(16) })
    // 上下预留 16vp 缓冲，防止首尾项长按放大与投影在列表边界被硬切。
    .contentStartOffset(16)
    .contentEndOffset(this.compact ? 16 : 20)
    .accessibilityText($r('app.string.profile_sort_hint'))
  }

  build() {
    Column() {
      Column() {
        this.Header()
      }
      .width('100%')
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 20, bottom: 0 })
      .opacity(this.entered ? 1 : 0)
      .translate({ y: this.entered ? 0 : ENTER_OFFSET })
      .animation(enterMotion(this.motion, 0))

      Column() {
        this.SortList()
      }
      .width('100%')
      .layoutWeight(this.compact ? 0 : 1)
      .clip(false)
      .opacity(this.entered ? 1 : 0)
      .translate({ y: this.entered ? 0 : ENTER_OFFSET })
      .animation(enterMotion(this.motion, 1))

      if (this.issue !== '') {
        Column() {
          NoteCard({ icon: $r('sys.symbol.exclamationmark_triangle'), text: this.issue, error: true })
        }
        .width('100%')
        .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 10 })
        .transition(sectionTransition(this.motion))
      }

      Column() {
        this.Actions()
      }
      .width('100%')
      .padding({ left: PAGE_GUTTER, right: PAGE_GUTTER, top: 2, bottom: 24 })
      .opacity(this.entered ? 1 : 0)
      .translate({ y: this.entered ? 0 : ENTER_OFFSET })
      .animation(enterMotion(this.motion, 2))
    }
    .width('100%')
    .height(this.compact ? undefined : '100%')
    .onAppear((): void => { this.entered = true; })
  }
}

@ComponentV2
@ReusableV2
struct ProfileSortRow {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require item: ProfileItem;
  @Param active: boolean = false;

  private titleText(): string {
    return this.item.name || hostOf(this.item.url) || this.item.id;
  }

  private sourceLabel(): ResourceStr {
    if (this.item.isSubscription) {
      return $r('app.string.profile_source_subscription');
    }
    return this.item.type === 'custom' ? $r('app.string.dash_profile_custom_type') :
      $r('app.string.profile_source_local');
  }

  build() {
    Row({ space: 12 }) {
      Column({ space: 3 }) {
        Row({ space: 6 }) {
          Text(this.titleText())
            .fontFamily(this.appStyle.fontFamily)
            .fontSize(16)
            .lineHeight(22)
            .fontWeight(600)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .flexShrink(1)
          if (this.active) {
            Text($r('app.string.profile_current'))
              .fontFamily(this.appStyle.fontFamily)
              .fontSize(11)
              .lineHeight(15)
              .fontWeight(600)
              .fontColor(this.appStyle.palette.brand)
              .padding({ left: 7, right: 7, top: 2, bottom: 2 })
              .backgroundColor(this.appStyle.palette.brandSoft)
              .borderRadius(10)
              .maxLines(1)
              .flexShrink(0)
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Text(this.sourceLabel())
          .fontFamily(this.appStyle.fontFamily)
          .fontSize(12.5)
          .lineHeight(17)
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      SymbolIcon({
        symbol: $r('sys.symbol.line_3_horizontal'),
        iconSize: 18,
        iconColor: $r('sys.color.icon_tertiary')
      })
        .margin({ right: 4 })
        .accessibilityText($r('app.string.profile_sort'))
    }
    .width('100%')
    .constraintSize({ minHeight: 62 })
    .padding({ left: 16, right: 12, top: 10, bottom: 10 })
    .alignItems(VerticalAlign.Center)
  }
}
