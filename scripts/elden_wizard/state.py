# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Resumable wizard state and checkout-relative paths."""
from __future__ import annotations

from dataclasses import asdict, dataclass, field
import json
from pathlib import Path
import sys
import tempfile

REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPTS_DIR = REPO_ROOT / "scripts"
DEFAULT_CONFIG = REPO_ROOT / "config/elden_config.toml"
DEFAULT_BOARD_TOML = REPO_ROOT / "boards/elden/board.toml"
DEFAULT_PROFILE = "gpu_touch_wifi_usb_v017_dpuflip"
DEFAULT_WORK_ROOT = Path.home() / "EldenMacOS-Work"


@dataclass
class WizardState:
    work_dir: str = str(DEFAULT_WORK_ROOT)
    profile: str = DEFAULT_PROFILE
    slot: str = "a"
    unlocked_bl: bool = False
    firehose_path: str = ""
    backup_dir: str = ""
    gpt_main0: str = ""
    gpt_backup0: str = ""
    gpt_main4: str = ""
    stock_boot: str = ""
    stock_vbmeta: str = ""
    fw_dir: str = ""
    sensors_pack: str = ""
    prebuilt_dir: str = ""
    prebuilt_tag: str = ""
    linux_prebuilt_dir: str = ""
    installer_img_path: str = ""
    upstream_dir: str = ""
    avb_key_path: str = ""
    disk_img: str = ""
    root_inventory: str = ""
    apple_trustcache: str = ""
    desktop_collection: str = ""
    tablet_ssh_host: str = "erhai@Lenovo-Legion-Y700-Gen-4.local"
    last_os_preset: str = "android-macos"
    last_bundle_dir: str = ""
    mirror_mode: str = "direct"
    custom_mirror_prefix: str = ""
    proxy_url: str = ""
    completed_steps: list[str] = field(default_factory=list)

    @classmethod
    def load(cls, work_dir: Path) -> "WizardState":
        state_file = work_dir / "wizard_state.json"
        st = cls(work_dir=str(work_dir))
        if state_file.is_file():
            try:
                raw = json.loads(state_file.read_text(encoding="utf-8"))
                if not isinstance(raw, dict):
                    raise ValueError(f"expected JSON object, got {type(raw).__name__}")
                defaults = cls(work_dir=str(work_dir))
                for f in cls.__dataclass_fields__.values():
                    if f.name not in raw:
                        continue
                    v = raw[f.name]
                    expected = getattr(defaults, f.name)
                    if isinstance(expected, bool):
                        if not isinstance(v, bool):
                            raise TypeError(f"field '{f.name}' must be bool, got {type(v).__name__}")
                    elif isinstance(expected, str):
                        if not isinstance(v, str):
                            raise TypeError(f"field '{f.name}' must be str, got {type(v).__name__}")
                    elif isinstance(expected, list):
                        if not isinstance(v, list) or not all(isinstance(item, str) for item in v):
                            raise TypeError(f"field '{f.name}' must be list[str], got {type(v).__name__}")
                    setattr(st, f.name, v)
                st.work_dir = str(work_dir)
                # Older wizards saved paths under work/ and out/ before the files were moved.
                if st.disk_img and Path(st.disk_img).parent.name == "volumes":
                    base = Path(st.disk_img).parent.parent
                    for attr, rel in (("root_inventory", "volumes/root-inventory.json"),
                                      ("apple_trustcache", "volumes/apple.trustcache"),
                                      ("desktop_collection", "out/driver-inputs/desktop_collection.bin")):
                        if not Path(getattr(st, attr)).is_file() and (base / rel).is_file():
                            setattr(st, attr, str(base / rel))
            except (OSError, json.JSONDecodeError, TypeError, ValueError) as exc:
                print(
                    f"[WARN] 读取 {state_file} 失败（{exc}），已重置为默认状态（slot=a, unlocked_bl=False），请核对槽位与设置。",
                    file=sys.stderr,
                )
                return cls(work_dir=str(work_dir))
        return st

    def record_assembly(self, work: Path, *, dry_run: bool = False) -> None:
        self.disk_img = str(work / "volumes/disk.img")
        self.root_inventory = str(work / "volumes/root-inventory.json")
        self.apple_trustcache = str(work / "volumes/apple.trustcache")
        self.desktop_collection = str(work / "out/driver-inputs/desktop_collection.bin")
        if not dry_run:
            self.mark_step("assemble_done")

    def preserve_mirror(self) -> None:
        # Keep this per-run snapshot outside the serialized dataclass fields.
        self._saved_mirror = self.mirror_mode

    def save(self) -> Path:
        wd = Path(self.work_dir)
        wd.mkdir(parents=True, exist_ok=True)
        path = wd / "wizard_state.json"
        with tempfile.TemporaryDirectory(dir=wd, prefix=".state-") as stage:
            tmp = Path(stage) / path.name
            data = asdict(self)
            data["mirror_mode"] = getattr(self, "_saved_mirror", self.mirror_mode)
            tmp.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
            tmp.replace(path)
        return path

    def mark_step(self, step: str) -> None:
        if step not in self.completed_steps:
            self.completed_steps.append(step)
        self.save()
