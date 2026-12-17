import { AppearanceState, appAppearance } from '../../components/AppearanceState';
import {
  displayNodeText, mapNodeHitRange, NodeHitRange, NodeNameParts, splitNodeTag
} from '../../components/NodeRegion';
import { ProxyNodeView } from './ProxyView';

/** 节点名，搜索时把命中的部分标成品牌色。 */
@ComponentV2
export struct ProxyNodeName {
  @Local private appStyle: AppearanceState = appAppearance;
  @Param @Require node: ProxyNodeView;
  @Param textSize: number = 14.5;
  @Param leading: number = 19;
  @Param lines: number = 2;
  // 把倍率或前缀标签交给旁边的小标签，名字只留线路和地区；窄卡或嵌套代理组传 false，保留原名。
  @Param stripTag: boolean = true;
  // 选中态是否将名称染成品牌色；单列行对齐首页节点抽屉，保持主文字色靠底色与徽章对勾标识。
  @Param accentSelected: boolean = true;

  @Computed
  get parts(): NodeNameParts {
    return this.stripTag ? splitNodeTag(this.node.name) :
      { name: this.node.name, tag: '', multiplier: -1, cutStart: 0, cutEnd: 0 };
  }

  private shown(): string {
    return displayNodeText(this.parts.name);
  }

  private hitRange(): NodeHitRange {
    return mapNodeHitRange(this.parts, this.node.hitStart, this.node.hitLength);
  }

  build() {
    if (this.hitRange().start < 0) {
      Text(this.shown())
        .fontFamily(this.appStyle.fontFamily)
        .fontSize(this.textSize)
        .lineHeight(this.leading)
        .fontWeight(600)
        .fontColor(this.accentSelected && (this.node.selected || this.node.pinned) ?
          this.appStyle.palette.brand : $r('sys.color.font_primary'))
        .maxLines(this.lines)
        .wordBreak(this.lines === 1 ? WordBreak.BREAK_ALL : WordBreak.BREAK_WORD)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    } else {
      Text() {
        Span(this.shown().slice(0, this.hitRange().start))
        Span(this.shown().slice(this.hitRange().start, this.hitRange().start + this.hitRange().length))
          .fontColor(this.appStyle.palette.brand)
        Span(this.shown().slice(this.hitRange().start + this.hitRange().length))
      }
      .fontFamily(this.appStyle.fontFamily)
      .fontSize(this.textSize)
      .lineHeight(this.leading)
      .fontWeight(600)
      .fontColor(this.accentSelected && (this.node.selected || this.node.pinned) ?
        this.appStyle.palette.brand : $r('sys.color.font_primary'))
      .maxLines(this.lines)
      .wordBreak(this.lines === 1 ? WordBreak.BREAK_ALL : WordBreak.BREAK_WORD)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
  }
}
