# PyInstaller build for the bridge. Run from the repo root:
#   pyinstaller bridge/installer/navglasses-bridge.spec
# Gives dist/navglasses-bridge/navglasses-bridge.exe (a folder build: starts faster and trips antivirus less than one file).
from pathlib import Path

root = Path(SPECPATH).parent  # bridge/

a = Analysis(
    [str(root / "navglasses_bridge.py")],
    pathex=[str(root)],
    datas=[(str(root / "status.html"), "."), (str(root / "settings.html"), ".")],
    hiddenimports=["serial.tools.list_ports", "serial.tools.list_ports_windows"],
    excludes=["tkinter", "unittest", "pydoc"],
)
pyz = PYZ(a.pure)
exe = EXE(pyz, a.scripts, [], exclude_binaries=True, name="navglasses-bridge", console=True, upx=False,
          icon=str(Path(SPECPATH) / "navglasses-bridge.ico"))
coll = COLLECT(exe, a.binaries, a.datas, name="navglasses-bridge", upx=False)
