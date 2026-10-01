"""Run with Blender --background --disable-autoexec --python install.py."""
from datetime import datetime
from pathlib import Path
import shutil
import sys

import bpy
import addon_utils

source = Path(__file__).with_name("ramcleaner_activity.py")
destination = Path(bpy.utils.user_resource("SCRIPTS", path="addons", create=True))
config = Path(bpy.utils.user_resource("CONFIG")) / "userpref.blend"
stamp = datetime.now().strftime("%Y%m%d-%H%M%S-%f")
if config.exists():
    backup = config.with_name(f"userpref.ramcleaner-backup-{stamp}.blend")
    shutil.copy2(config, backup)
    print(f"Preferences backup: {backup}")
target = destination / source.name
if target.exists():
    shutil.copy2(target, target.with_name(f"{target.name}.backup-{stamp}"))
shutil.copy2(source, target)
if str(destination) not in sys.path:
    sys.path.append(str(destination))
addon_utils.modules_refresh()
bpy.ops.preferences.addon_enable(module="ramcleaner_activity")
if "ramcleaner_activity" not in bpy.context.preferences.addons:
    raise RuntimeError("RamCleaner Activity could not be enabled")
bpy.ops.wm.save_userpref()
print(f"RamCleaner Activity installed and enabled: {target}")
