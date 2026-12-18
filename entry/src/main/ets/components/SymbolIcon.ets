import { AppIcon } from './AppIcon';

export interface SymbolIconRule {
  key: string;
  solid: boolean;
}

function rule(key: string, solid: boolean = false): SymbolIconRule {
  return { key: key, solid: solid };
}

// 系统符号名 → 设计稿「粗线圆润」图标集。表里没有的符号继续用系统符号。
// 系统符号资源只有数字 id，没有名字，所以用 $r 的 id 建表。
const SYMBOL_RULES: Map<number, SymbolIconRule> = new Map<number, SymbolIconRule>([
  [$r('sys.symbol.bolt').id, rule('speedtest')],
  [$r('sys.symbol.bolt_fill').id, rule('speedtest', true)],
  [$r('sys.symbol.chevron_left').id, rule('back')],
  [$r('sys.symbol.chevron_right').id, rule('forward')],
  [$r('sys.symbol.chevron_down').id, rule('expand')],
  [$r('sys.symbol.chevron_up').id, rule('collapse')],
  [$r('sys.symbol.plus').id, rule('add')],
  [$r('sys.symbol.plus_circle').id, rule('add')],
  [$r('sys.symbol.minus').id, rule('remove')],
  [$r('sys.symbol.minus_circle').id, rule('remove')],
  [$r('sys.symbol.checkmark').id, rule('done')],
  [$r('sys.symbol.checkmark_circle').id, rule('selected')],
  [$r('sys.symbol.checkmark_circle_fill').id, rule('selected', true)],
  [$r('sys.symbol.circle').id, rule('unselected')],
  [$r('sys.symbol.xmark').id, rule('close')],
  [$r('sys.symbol.list_bullet').id, rule('addedRules')],
  [$r('sys.symbol.trash').id, rule('delete')],
  [$r('sys.symbol.doc_text').id, rule('profiles')],
  [$r('sys.symbol.doc_text_fill').id, rule('profiles', true)],
  [$r('sys.symbol.doc_plaintext').id, rule('logs')],
  [$r('sys.symbol.rectangle_on_rectangle').id, rule('copy')],
  [$r('sys.symbol.link').id, rule('link')],
  [$r('sys.symbol.link_slash').id, rule('unlink')],
  [$r('sys.symbol.arrow_clockwise').id, rule('refresh')],
  [$r('sys.symbol.arrow_2_circlepath').id, rule('sync')],
  [$r('sys.symbol.picture').id, rule('image')],
  [$r('sys.symbol.ellipsis_circle').id, rule('more')],
  [$r('sys.symbol.square_and_pencil').id, rule('edit')],
  [$r('sys.symbol.pencil_line').id, rule('edit')],
  [$r('sys.symbol.scope').id, rule('locate')],
  [$r('sys.symbol.magnifyingglass').id, rule('search')],
  [$r('sys.symbol.exclamationmark_circle').id, rule('warning')],
  [$r('sys.symbol.exclamationmark_triangle').id, rule('warning')],
  [$r('sys.symbol.info_circle').id, rule('info')],
  [$r('sys.symbol.slider_horizontal_2').id, rule('filter')],
  [$r('sys.symbol.line_3_horizontal').id, rule('drag')],
  [$r('sys.symbol.sort').id, rule('sort')],
  [$r('sys.symbol.connection').id, rule('connections')],
  [$r('sys.symbol.waveform_path_ecg_square').id, rule('connections')],
  [$r('sys.symbol.wifi').id, rule('network')],
  [$r('sys.symbol.wifi_router').id, rule('intranet')],
  [$r('sys.symbol.nearby_devices').id, rule('lan')],
  [$r('sys.symbol.square_grid_2x2').id, rule('dashboard')],
  [$r('sys.symbol.house').id, rule('dashboard')],
  [$r('sys.symbol.house_fill').id, rule('dashboard', true)],
  [$r('sys.symbol.memory_module').id, rule('memory')],
  [$r('sys.symbol.square_stack_3d').id, rule('ruleSets')],
  [$r('sys.symbol.rectangle_stack').id, rule('ruleSets')],
  [$r('sys.symbol.gauge_with_dots_needle_33percent').id, rule('speedtest')],
  [$r('sys.symbol.play_circle').id, rule('run')],
  [$r('sys.symbol.paintpalette').id, rule('theme')],
  [$r('sys.symbol.cloud').id, rule('backup')],
  [$r('sys.symbol.cloud_and_arrow_down').id, rule('backup')],
  [$r('sys.symbol.checkmark_shield').id, rule('verified')],
  [$r('sys.symbol.lock_shield').id, rule('encrypted')],
  [$r('sys.symbol.key_shield').id, rule('vpn')],
  [$r('sys.symbol.arrow_down').id, rule('download')],
  [$r('sys.symbol.arrow_up').id, rule('upload')],
  [$r('sys.symbol.arrow_down_to_line').id, rule('download')],
  [$r('sys.symbol.square_and_arrow_down').id, rule('import')],
  [$r('sys.symbol.paperplane').id, rule('proxies')],
  [$r('sys.symbol.paperplane_fill').id, rule('proxies', true)],
  [$r('sys.symbol.eye_slash').id, rule('hide')],
  [$r('sys.symbol.route').id, rule('split')],
  [$r('sys.symbol.arrow_triangle_divide').id, rule('split')],
  [$r('sys.symbol.arrow_triangle_merge').id, rule('merge')],
  [$r('sys.symbol.arrow_left_arrow_right').id, rule('switch')],
  [$r('sys.symbol.play').id, rule('start')],
  [$r('sys.symbol.play_fill').id, rule('start', true)],
  [$r('sys.symbol.pause').id, rule('pause')],
  [$r('sys.symbol.power').id, rule('power')],
  [$r('sys.symbol.layer').id, rule('group')],
  [$r('sys.symbol.clock').id, rule('expiry')],
  [$r('sys.symbol.calendar').id, rule('expiry')],
  [$r('sys.symbol.character_textbox').id, rule('input')],
  [$r('sys.symbol.arrow_right').id, rule('jump')],
  [$r('sys.symbol.arrowshape_turn_up_right').id, rule('jump')],
  [$r('sys.symbol.undo').id, rule('undo')],
  [$r('sys.symbol.redo').id, rule('redo')],
  [$r('sys.symbol.textformat').id, rule('textSize')],
  [$r('sys.symbol.histogram').id, rule('traffic')],
  [$r('sys.symbol.folder').id, rule('folder')],
  [$r('sys.symbol.wrench_and_screwdriver').id, rule('tools')],
  [$r('sys.symbol.qrcode').id, rule('scan')],
  [$r('sys.symbol.pin').id, rule('prefer')]
]);

// 与 SymbolGlyph 同参的图标：设计稿图标集里有的用它，没有的退回系统符号。
@ComponentV2
export struct SymbolIcon {
  @Param symbol: Resource = $r('sys.symbol.circle');
  @Param iconSize: number = 16;
  @Param iconColor: ResourceColor = $r('sys.color.icon_primary');

  @Computed
  get matched(): SymbolIconRule | undefined {
    return SYMBOL_RULES.get(this.symbol.id);
  }

  build() {
    if (this.matched !== undefined) {
      AppIcon({ name: this.matched.key, iconSize: this.iconSize, iconColor: this.iconColor, solid: this.matched.solid })
    } else {
      SymbolGlyph(this.symbol)
        .fontSize(this.iconSize)
        .fontColor([this.iconColor])
        .width(this.iconSize)
        .height(this.iconSize)
    }
  }
}

// 按系统符号资源查它在设计稿图标集里的对应项，菜单图标等不能放自定义组件的地方用。
export function symbolIconRule(symbol: Resource): SymbolIconRule | undefined {
  return SYMBOL_RULES.get(symbol.id);
}
