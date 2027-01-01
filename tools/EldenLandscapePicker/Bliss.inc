// SPDX-License-Identifier: BSD-2-Clause-Patent
typedef struct {
  UINT32 Offset, Length, Width, Height;
} Tile;
@@TILES@@

@@ART@@
typedef EFI_GRAPHICS_OUTPUT_BLT_PIXEL Pixel;
STATIC Pixel Scratch[380 * 1904];
STATIC CONST Tile *CONST Background[] = {
  &Strip0, &Strip1, &Strip2, &Strip3, &Strip4, &Strip5, &Strip6, &Strip7, &Strip8, &Strip9
};
STATIC Pixel Panorama[10 * 380 * 1904];
STATIC BOOLEAN HasPanorama;
STATIC BOOLEAN Highlight[2];
enum { WinkStart = 17, WinkEnd = 20 };
STATIC CONST Tile *CONST Caps[2][2][2] = {
  { {&Cap0_Dual_0, &Cap0_Dual_1}, {&Cap0_Single_0, &Cap0_Single_1} },
  { {&Cap1_Dual_0, &Cap1_Dual_1}, {&Cap1_Single_0, &Cap1_Single_1} }
};
STATIC BOOLEAN Active, Single, Played;
STATIC UINTN Step, Duration;
STATIC INTN Entries[2];

STATIC BOOLEAN Length(CONST UINT8 **Src, CONST UINT8 *End, UINTN *Size)
{
  if (*Size != 15) return TRUE;
  UINT8 Extra;
  do {
    if (*Src == End) return FALSE;
    Extra = *(*Src)++;
    *Size += Extra;
  } while (Extra == 255);
  return TRUE;
}

// Independent LZ4 blocks. Never read an earlier tile or write beyond this tile.
STATIC BOOLEAN Unpack(CONST Tile *T, Pixel *Buffer, UINTN Capacity)
{
  UINTN Size = (UINTN)T->Width * T->Height * sizeof(Pixel);
  if (Size > Capacity || (UINTN)T->Offset + T->Length > sizeof (PanelData))
    return FALSE;
  CONST UINT8 *Src = PanelData + T->Offset, *End = Src + T->Length;
  UINT8 *Base = (UINT8 *)Buffer, *Dst = Base, *Limit = Base + Size;
  while (Src < End) {
    UINT8 Code = *Src++;
    UINTN Plain = Code >> 4, Match = Code & 15;
    if (!Length(&Src, End, &Plain) || Plain > (UINTN)(End - Src) || Plain > (UINTN)(Limit - Dst))
      return FALSE;
    while (Plain >= 8) {
      __builtin_memcpy(Dst, Src, 8);
      Dst += 8;
      Src += 8;
      Plain -= 8;
    }
    while (Plain--) *Dst++ = *Src++;
    if (Src == End) return Dst == Limit;
    if (End - Src < 2) return FALSE;
    UINTN Back = Src[0] + (Src[1] << 8);
    Src += 2;
    if (!Back || Back > (UINTN)(Dst - Base) || !Length(&Src, End, &Match))
      return FALSE;
    Match += 4;
    if (Match > (UINTN)(Limit - Dst)) return FALSE;
    // Copy forward, including repeated runs shorter than the full match.
    if (Back >= 8) {
      while (Match >= 8) {
        __builtin_memcpy(Dst, Dst - Back, 8);
        Dst += 8;
        Match -= 8;
      }
    }
    while (Match--) {
      *Dst = *(Dst - Back);
      ++Dst;
    }
  }
  return FALSE;
}

STATIC VOID Paint(UNIXNU_UI *Ui, CONST Tile *T, UINTN X, UINTN Y)
{
  if (X + T->Width > Ui->Height || Y + T->Height > Ui->Width || !Unpack(T, Scratch, sizeof(Scratch))) return;
  Ui->Gop->Blt(Ui->Gop, Scratch, EfiBltBufferToVideo, 0, 0, Ui->Width - Y - T->Height,
               X, T->Height, T->Width, T->Height * sizeof(Pixel));
}

STATIC VOID Rect(UNIXNU_UI *Ui, UINTN X, UINTN Y, UINTN W, UINTN H, Pixel C)
{
  if (W && H && X + W <= Ui->Height && Y + H <= Ui->Width)
    Ui->Gop->Blt(Ui->Gop, &C, EfiBltVideoFill, 0, 0, Ui->Width - Y - H, X, H, W, 0);
}

STATIC UINTN KeyTop(UINTN Os)
{
  return Single ? SINGLE_TOP : Top[Os];
}


// Only two positively identified OS cards are eligible. Utility actions stay
// with the stock dispatcher. Installer, recovery and confirmation screens
// keep their original renderers and input paths.
STATIC BOOLEAN BlissOs(UINTN Index)
{
  return Active && (Index == (UINTN)Entries[0] || Index == (UINTN)Entries[1]);
}

STATIC VOID BlissInit(CONST UNIXNU_CONFIG *Config, CONST UNIXNU_UI *Ui)
{
  Active = FALSE;
  if (!mRotated || mRotDeg != 270 || mPhysW != 1904 || mPhysH != 3040 ||
      mLay.os_count != 2 || Config->Error[0] || Config->Notice[0] || Ui->Notice[0])
    return;
  Entries[0] = Entries[1] = -1;
  for (UINTN I = 0; I < Config->EntryCount; ++I) {
    CONST UNIXNU_ENTRY *Entry = &Config->Entries[I];
    if (IsUtil(Entry)) continue;
    if (Entry->Confirm || !Entry->Id) return;
    if (Entry->Type == UniXNUEntryXnu && !AsciiStriCmp(Entry->Id, "macos"))
      Entries[1] = (INTN)I;
    else if (Entry->Type == UniXNUEntryAction && Entry->Action == UniXNUActionAndroid &&
             !AsciiStriCmp(Entry->Id, "android"))
      Entries[0] = (INTN)I;
    else return;
  }
  if (Entries[0] < 0 || Entries[1] < 0) return;
  for (UINTN I = 0; I < mLay.count; ++I) {
    struct picker_slot *Slot = &mLay.slots[I];
    if (Slot->kind == PICKER_SLOT_LANG || Slot->kind == PICKER_SLOT_UTIL)
      Slot->y = 1670;
  }
  mLay.status_y = 1760;
  mLay.hint_y = 1834;
  mLay.notice_y = 0;
  Highlight[0] = Highlight[1] = FALSE;
  Active = TRUE;
}

INTN BlissHit(UINT32 X, UINT32 Y)
{
  if (!Active || X >= 3040 || Y >= 1904) return -1;
  INTN U = X, V = Y;
  for (UINTN Os = 0; Os < 2; ++Os) {
    if (Entries[Os] < 0) continue;
    INTN Dx = ABS(U - 612) - 361;
    INTN Dy = ABS(V - (INTN)KeyTop(Os) - 234) - 101;
    Dx = MAX(Dx, 0);
    Dy = MAX(Dy, 0);
    if (Dx * Dx + Dy * Dy <= 101 * 101) return Entries[Os];
  }
  return -1;
}

VOID BlissEntry(UNIXNU_UI *Ui, UNIXNU_CONFIG *Config, UINTN Index, BOOLEAN Selected)
{
  if (!BlissOs(Index) || Index >= Config->EntryCount) return;
  UINTN Os = Entries[1] == (INTN)Index;
  Highlight[Os] = Selected != 0;
  if (Step >= FadeStart[Os] + ARRAY_SIZE(Fade[Os]))
    Paint(Ui, Caps[Os][Single][Highlight[Os]], 100, KeyTop(Os));
}

// The default tile is already highlighted. Give it the same immediate
// acknowledgement as the other OS, even when the loader takes a few seconds.
STATIC VOID PanelConfirm(UNIXNU_UI *Ui, UNIXNU_CONFIG *Config, UINTN Index)
{
  if (!BlissOs(Index) || Index >= Config->EntryCount) return;
  UINTN Os = Entries[1] == (INTN)Index;
  UINTN Y = KeyTop(Os) + 234;
  Rect(Ui, 540, Y + 83, 370, 10, (Pixel){218,132,31,0});
  // Replace the arrow inside its existing circle with a white check.
  for (INTN X = -25; X <= 25; ++X) {
    for (INTN Dy = -25; Dy <= 25; ++Dy) {
      INTN Line = X < -5 ? X + 16 : 6 - X;
      BOOLEAN Ink = X >= -19 && X <= 19 && ABS(Dy - Line) <= 4;
      Scratch[(X + 25) * 51 + 25 - Dy] = Ink ? (Pixel){255,255,255,0} : (Pixel){169,94,66,0};
    }
  }
  Ui->Gop->Blt(Ui->Gop, Scratch, EfiBltBufferToVideo, 0, 0, Ui->Width - Y - 26,
               952, 51, 51, 51 * sizeof(Pixel));
}

STATIC VOID ReleasePanorama(VOID)
{
  HasPanorama = FALSE;
}

// Scanlines are horizontal positions after the panel rotation. Reuse the same
// decoded artwork for every viewport, including the last frame on early input.
STATIC BOOLEAN LoadPanorama(VOID)
{
  HasPanorama = TRUE;
  for (UINTN I = 0; I < ARRAY_SIZE(Background); ++I) {
    if (!Unpack(Background[I], Panorama + I * ARRAY_SIZE(Scratch), sizeof(Scratch))) {
      ReleasePanorama();
      return FALSE;
    }
  }
  return TRUE;
}

STATIC VOID Viewport(UNIXNU_UI *Ui, UINTN Offset)
{
  Ui->Gop->Blt(Ui->Gop, Panorama + Offset * Ui->Width, EfiBltBufferToVideo,
               0, 0, 0, 0, Ui->Width, Ui->Height, Ui->Width * sizeof(Pixel));
}

STATIC VOID PaintTitle(UNIXNU_UI *Ui, BOOLEAN Final)
{
  if (Final) {
    Paint(Ui, Logo[ARRAY_SIZE(Logo)-1], LOGO_X, LOGO_Y);
    Paint(Ui, Caption[ARRAY_SIZE(Caption)-1], CAPTION_X, CAPTION_Y);
    return;
  }
  if (Step >= LOGO_START && Step < LOGO_START + ARRAY_SIZE(Logo))
    Paint(Ui, Logo[Step - LOGO_START], LOGO_X, LOGO_Y);
  if (Step >= CAPTION_START && Step < CAPTION_START + ARRAY_SIZE(Caption))
    Paint(Ui, Caption[Step - CAPTION_START], CAPTION_X, CAPTION_Y);
}

STATIC VOID PanelNextFrame(UNIXNU_UI *Ui)
{
  if (Step >= WinkEnd) return;
  ++Step;
  if (Step < ARRAY_SIZE(Pan)) {
    Viewport(Ui, Pan[Step]);
    if (Step + 1 == ARRAY_SIZE(Pan)) ReleasePanorama();
  }
  PaintTitle(Ui, FALSE);
  for (UINTN Os = 0; Os < 2; ++Os) {
    if (Step < FadeStart[Os]) continue;
    UINTN Frame = Step - FadeStart[Os];
    if (Frame < ARRAY_SIZE(Fade[Os]))
      Paint(Ui, Fade[Os][Frame], 100, Top[Os]);
    else if (Frame == ARRAY_SIZE(Fade[Os]))
      Paint(Ui, Caps[Os][0][Highlight[Os]], 100, Top[Os]);
  }
  if (Step == WinkStart || Step == WinkEnd)
    Paint(Ui, Step == WinkStart ? &Wink : &OpenEye, EYE_X, EYE_Y);
}

STATIC VOID PanelFinish(UNIXNU_UI *Ui)
{
  if (Step >= WinkEnd) return;
  if (HasPanorama) {
    Viewport(Ui, 0);
    ReleasePanorama();
  }
  PaintTitle(Ui, TRUE);
  if (Step >= WinkStart) Paint(Ui, &OpenEye, EYE_X, EYE_Y);
  for (UINTN Os = 0; Os < 2; ++Os)
    Paint(Ui, Caps[Os][0][Highlight[Os]], 100, Top[Os]);
  Step = WinkEnd;
}

STATIC VOID BlissFrame(UNIXNU_UI *Ui, UNIXNU_CONFIG *Config)
{

  Duration = 0;
  ReleasePanorama();
  if (!Played && !Single && !Config->Error[0] && !Config->Notice[0] && !Ui->Notice[0] &&
      Config->DefaultIndex == (UINTN)Entries[1] && LoadPanorama()) {
    Step = 0;
    Viewport(Ui, Pan[0]);
  } else {
    Step = WinkEnd;
    for (UINTN I = 0; I < Ui->Height / 380; ++I)
      Paint(Ui, Background[I], I * 380, 0);
    PaintTitle(Ui, TRUE);
  }
  Played = TRUE;
}

STATIC VOID BlissBar(UNIXNU_UI *Ui, CONST UNIXNU_CONFIG *Config, UINTN TargetIdx,
                                  BOOLEAN Terminal, BOOLEAN HasInput, INTN RemMs)
{
  if (!BlissOs(TargetIdx) || Terminal || TargetIdx >= Config->EntryCount) return;
  (VOID)HasInput;
  UINTN Os = Entries[1] == (INTN)TargetIdx;
  UINTN Y = KeyTop(Os) + 317;
  if (RemMs < 0) {
    Duration = 0;
    return;
  }
  if ((UINTN)RemMs > Duration) Duration = RemMs;
  if (Step < FadeStart[Os] + ARRAY_SIZE(Fade[Os])) return;
  UINTN Width = Duration ? (UINTN)RemMs * 370 / Duration : 0;
  Rect(Ui, 540, Y, Width, 10, (Pixel){218,132,31,0});
  Rect(Ui, 540 + Width, Y, 370 - Width, 10, (Pixel){238,216,190,0});
}


STATIC VOID BlissTools(UNIXNU_UI *Ui, UNIXNU_CONFIG *Config, UINTN Selected)
{
  for (UINTN I = 0; I < mLay.count; ++I) {
    if (!BlissOs(I)) UniXNUUiPickerDrawEntry(Ui, Config, I, I == Selected);
  }
}

VOID BlissTick(UNIXNU_UI *Ui, UNIXNU_CONFIG *Config, UINTN Selected, BOOLEAN Finish)
{
  if (!Active || !UniXNUUiPickerIsActive(Ui) || Step >= WinkEnd) return;
  if (Finish) PanelFinish(Ui);
  else PanelNextFrame(Ui);
  BlissTools(Ui, Config, Selected);
}

BOOLEAN BlissTouch(UNIXNU_UI *Ui, UNIXNU_CONFIG *Config, INTN Hit)
{
  if (Hit < 0 || !BlissOs((UINTN)Hit)) return FALSE;
  BlissEntry(Ui, Config, (UINTN)Entries[0], Hit == Entries[0]);
  BlissEntry(Ui, Config, (UINTN)Entries[1], Hit == Entries[1]);
  PanelConfirm(Ui, Config, (UINTN)Hit);
  return TRUE;
}
