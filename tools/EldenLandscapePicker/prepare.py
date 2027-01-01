# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Generate a source overlay for the patched elden tree. Never modify the input."""
from pathlib import Path
import argparse
import hashlib
import re
import tempfile

HERE = Path(__file__).resolve().parent
EXPECTED = {
    'UiPicker.c': 'c5f297b3b5a2f7333256cce642b6a37bffa3401d9ec92a13d87239b82bc23592',
    'unixnu-boot-manager.patch': '9512cd94c389da3cb33d26e74d12772790e2190cf258e6a7e9b89610d1a1e743',
    'PickerLogic.h': '95b6e0a70675fb2074846b2e189155df355a7dc2041908c9565f07f9e4156bfc',
}

def replace_once(text, anchor, replacement):
    if text.count(anchor) != 1:
        raise ValueError('无法唯一定位 ' + anchor[:60])
    return text.replace(anchor, replacement)

def renderer(text, art_path):
    if not art_path.is_file() or art_path.stat().st_size != 7_968_253:
        raise ValueError('图集缺失或大小不匹配')
    art = art_path.read_bytes()
    if hashlib.sha256(art).hexdigest() != '3379f588c0a20813d4489a7aa69b804342c7fd76f24ba621e8910a954f52f979':
        raise ValueError('画面校验失败')
    lines = (','.join(map(str, art[i:i+32])) for i in range(0, len(art), 32))
    array = 'STATIC CONST UINT8 PanelData[] = {\n' + ',\n'.join(lines) + '\n};'
    insert = (HERE / 'Bliss.inc').read_text(encoding='utf-8')
    tiles = (HERE / 'tiles.h').read_text(encoding='utf-8')
    insert = replace_once(insert, '@@TILES@@', tiles)
    insert = replace_once(insert, '@@ART@@', array)
    text = replace_once(text, 'VOID UniXNUUiPickerInit (', insert+'\nVOID UniXNUUiPickerInit (')
    text = replace_once(text, '  mActive  = FALSE;', '  Active = FALSE;\n  mActive  = FALSE;')
    text = replace_once(text, '    Ui->VisibleRows = mLay.count;', '''    Ui->VisibleRows = mLay.count;
    BlissInit(Config, Ui);''')
    text = replace_once(text, '  CONST struct picker_slot       *S', '''  if (BlissOs(Index)) {
    BlissEntry(Ui, Config, Index, Selected);
    return;
  }
  CONST struct picker_slot       *S''')
    text = replace_once(text, '  FillRect (Ui->Gop, 0, 0, mLay.w, mLay.h, mPal[C_BG]);', '''  if (Active) {
    BlissFrame(Ui, Config);
    return;
  }
  FillRect (Ui->Gop, 0, 0, mLay.w, mLay.h, mPal[C_BG]);''')
    text = replace_once(text, '  DrawBanner (Ui, Config);\n  for', '  if (!Active) DrawBanner (Ui, Config);\n  for')
    text = replace_once(text, '  CHAR16  Buf[128];', '''  if (Active && !Terminal && HasInput && RemMs >= 0 && BlissOs(TargetIdx)) {
    BlissBar(Ui, Config, TargetIdx, Terminal, HasInput, RemMs);
    return;
  }
  CHAR16  Buf[128];''')
    return replace_once(text, '{ return mActive ? (INTN)picker_hit_test (&mLay, X, Y) : -1; }', '''{
  if (!mActive) return -1;
  INTN Hit = (INTN)picker_hit_test(&mLay, X, Y);
  if (!Active) return Hit;
  if (Hit >= 0 && !BlissOs((UINTN)Hit)) return Hit;
  return BlissHit(X, Y);
}''')

def menu_patch(patch):
    # Insert into the upstream Menu.c diff. Count changed new-side hunk lines.
    start = patch.index('diff --git a/package/UniXNUPkg/Library/UniXNULib/Menu.c ')
    end = patch.index('\ndiff --git ', start)
    section = patch[start:end]
    section = replace_once(section, '+#include "MinimalLogic.h"', '''+#include "MinimalLogic.h"
+VOID BlissTick(UNIXNU_UI *, UNIXNU_CONFIG *, UINTN, BOOLEAN);
+BOOLEAN BlissTouch(UNIXNU_UI *, UNIXNU_CONFIG *, INTN);''')
    section = replace_once(section, '+    Status = MenuWait (EventCount, Events, &Signaled);', '''+    Status = MenuWait (EventCount, Events, &Signaled);
+    if (!EFI_ERROR(Status) && Picker) {
+      BlissTick(Ui, Config, Selected, Signaled != 0 || RemainingMs <= TICK_MS || !HasInput || CountdownTerminal);
+    }''')
    section = replace_once(section, '+        enum picker_tap_act  Act = picker_resolve_tap', '''+        if (BlissTouch(Ui, Config, Hit)) {
+          Selected = (UINTN)Hit;
+          break;
+        }
+        enum picker_tap_act  Act = picker_resolve_tap''')
    headers = list(re.finditer(r'^@@ -(\d+),(\d+) \+(\d+),(\d+) @@',section,re.M))
    shift = 0
    chunks = [section[:headers[0].start()]]
    for i, header in enumerate(headers):
        stop = headers[i+1].start() if i+1<len(headers) else len(section)
        old_start, old_len, new_start, new_len = map(int, header.groups())
        body = section[header.end():stop]
        rows = body.splitlines()[1:]
        count = sum(line.startswith((' ', '+')) for line in rows)
        if sum(line.startswith((' ', '-')) for line in rows) != old_len:
            raise ValueError('菜单补丁上下文不一致')
        chunks.append(f'@@ -{old_start},{old_len} +{new_start+shift},{count} @@'+body)
        shift += count-new_len
    if shift != 9:
        raise ValueError('补丁长度异常')
    return patch[:start]+''.join(chunks)+patch[end:]

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('boot_manager', type=Path, help='已应用 elden 补丁的 boot-manager 目录')
    parser.add_argument('output', type=Path, help='新的输出目录')
    parser.add_argument('--art', type=Path, required=True, help='本地横屏图集 tiles.bin')
    args = parser.parse_args()
    if args.output.exists():
        raise FileExistsError('输出目录已存在，请指定新目录')
    inputs = {}
    for name, digest in EXPECTED.items():
        data = (args.boot_manager/name).read_text(encoding='utf-8')
        if hashlib.sha256(data.encode()).hexdigest() != digest:
            raise ValueError(name+' 与 v1.1.1-elden 补丁基线不同')
        inputs[name] = data
    with tempfile.TemporaryDirectory(dir=args.output.parent) as tmp:
        root = Path(tmp)/'overlay'
        root.mkdir()
        patch = menu_patch(inputs['unixnu-boot-manager.patch'])
        source = renderer(inputs['UiPicker.c'], args.art)
        (root / 'unixnu-boot-manager.patch').write_text(patch, encoding='utf-8', newline='\n')
        (root / 'UiPicker.c').write_text(source, encoding='utf-8', newline='\n')
        root.rename(args.output)
    print('已生成两份独立源码，待编译及实机验收。')

if __name__ == '__main__':
    main()
