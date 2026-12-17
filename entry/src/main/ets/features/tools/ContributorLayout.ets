import { ContributorPerson, personWeight } from './ContributorsData';
import { CENTER_Y_RATIO, DESIGN_HEIGHT, DESIGN_WIDTH } from './ContributorReplayModel';

const FAN_SIZES: number[] = [64, 50, 42, 34];
const FAN_SLOTS = FAN_SIZES.length * 2 - 1;
export const FAN_OVERLAP = 10;

export interface ContributorPhotoItem {
  person: ContributorPerson;
  size: number;
  order: number;
}

export class ContributorPhoto {
  readonly items: ContributorPhotoItem[] = [];
  readonly extraCount: number;
  readonly outerSize: number = FAN_SIZES[FAN_SIZES.length - 1];
  readonly width: number;

  constructor(people: ContributorPerson[]) {
    // 超过七人时，+N 占最右一席，与左端头像等大，首位仍在正中。
    const count = people.length > FAN_SLOTS ? FAN_SLOTS - 1 : people.length;
    this.extraCount = people.length - count;
    const ranked = people.slice().sort((a: ContributorPerson, b: ContributorPerson): number =>
      personWeight(b) - personWeight(a));
    let total = this.extraCount > 0 ? this.outerSize - FAN_OVERLAP : 0;
    for (let rank = 0; rank < count; rank++) {
      const order = rank % 2 === 1 ? -(rank + 1) / 2 : rank / 2;
      const size = FAN_SIZES[Math.abs(order)];
      this.items.push({ person: ranked[rank], size: size, order: order });
      total += size - (rank === 0 ? 0 : FAN_OVERLAP);
    }
    this.items.sort((a: ContributorPhotoItem, b: ContributorPhotoItem): number => a.order - b.order);
    this.width = total;
  }
}

// 画布和手势都用窗口内的 vp 坐标，缩放只作用于拼图，控件保留原尺寸。
export class ReplayLayout {
  readonly width: number;
  readonly height: number;
  readonly headerTop: number;
  readonly controlsBottom: number;
  readonly centerY: number;
  readonly unit: number;

  constructor(width: number, height: number, wide: boolean, topInset: number, bottomInset: number) {
    this.width = width;
    this.height = height;
    if (!wide) {
      this.headerTop = topInset + 12;
      this.controlsBottom = bottomInset + 8;
      this.unit = width / DESIGN_WIDTH;
      this.centerY = height * CENTER_Y_RATIO;
      return;
    }
    this.headerTop = Math.max(52, topInset + 12);
    this.controlsBottom = Math.max(40, bottomInset + 8);
    // 设计稿的舞台在 176 和窗口底边上方 236 之间。矮自由窗口先收紧标题下的空白，再缩小拼图。
    const bottom = height - this.controlsBottom - 196;
    const top = this.headerTop + Math.max(88, Math.min(124, bottom - this.headerTop - 360 * 0.8));
    this.unit = Math.min(1.4, (width - 48) / DESIGN_WIDTH, Math.max(1, bottom - top) / 360);
    // 设计舞台以 y=410 为缩放原点，绘图坐标的原点略高。
    this.centerY = (top + bottom) / 2 + (CENTER_Y_RATIO * DESIGN_HEIGHT - 410) * this.unit;
  }
}
