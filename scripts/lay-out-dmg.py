"""Usage: scripts/lay-out-dmg.py <ds_store wheel> <mac_alias wheel> <volume> [--check]

Writes the .DS_Store of a disk image, mounted with write access: how Finder shows its window.
With --check it only reads the finished image, and fails if the layout isn't all there. Run
by scripts/make-dmg.sh, which downloads the two wheels, with macOS's own Python.
"""
import os
import sys

# A wheel is a zip file, and Python can import from one.
sys.path[:0] = sys.argv[1:3]
from ds_store import DSStore  # noqa: E402
from mac_alias import ALIAS_EJECTABLE_DISK, Alias  # noqa: E402

volume = os.path.realpath(sys.argv[3])
picture = os.path.join(volume, ".background", "background.tiff")
app = next(name for name in sorted(os.listdir(volume)) if name.endswith(".app"))

# In points. The picture is 640 x 400, from scripts/draw-dmg-background.swift. The window's size
# includes its title bar, 32 points on macOS 26.
WINDOW = (640, 432)
ICONS = {app: (160, 210), "Applications": (480, 210)}

window = {
    # From the bottom left of the screen.
    "WindowBounds": "{{200, 300}, {%d, %d}}" % WINDOW,
    "ShowSidebar": False,
    "ContainerShowSidebar": False,
    "ShowToolbar": False,
    "ShowStatusBar": False,
    "ShowTabView": False,
    "ShowPathbar": False,
    "PreviewPaneVisibility": False,
    "SidebarWidth": 0,
}
# Finder ignores all of it if something is missing.
icon_view = {
    "viewOptionsVersion": 1,
    "arrangeBy": "none",
    "iconSize": 128.0,
    "textSize": 13.0,
    "labelOnBottom": True,
    "showIconPreview": True,
    "showItemInfo": False,
    "gridOffsetX": 0.0,
    "gridOffsetY": 0.0,
    "gridSpacing": 100.0,
    "scrollPositionX": 0.0,
    "scrollPositionY": 0.0,
    "backgroundColorRed": 1.0,
    "backgroundColorGreen": 1.0,
    "backgroundColorBlue": 1.0,
    "backgroundType": 2,  # a picture
}
# Never add a `pBBk` record, a newer way to name the picture: since macOS 26.2, Finder shows
# no picture at all if there is one.


def write():
    alias = Alias.for_file(picture)
    # Where the image is mounted at a user's, not in the temporary folder that it is now in.
    alias.volume.posix_path = b"/Volumes/" + alias.volume.name
    # mac_alias says a fixed disk, which macOS never takes for a disk image. It then goes by the
    # name alone, and shows the picture of another version's image if that is open too.
    alias.volume.disk_type = ALIAS_EJECTABLE_DISK
    with DSStore.open(os.path.join(volume, ".DS_Store"), "w+") as store:
        store["."]["vSrn"] = ("long", 1)
        store["."]["bwsp"] = window
        store["."]["icvp"] = dict(icon_view, backgroundImageAlias=alias.to_bytes())
        store["."]["icvl"] = ("type", b"icnv")  # as icons
        for name, place in ICONS.items():
            store[name]["Iloc"] = place


def check():
    with DSStore.open(os.path.join(volume, ".DS_Store"), "r") as store:
        records = {(entry.filename, entry.code): entry.value for entry in store}
    layout = dict(records.pop((".", b"icvp")))
    alias = Alias.from_bytes(bytes(layout.pop("backgroundImageAlias")))
    expected = {(".", b"vSrn"): 1, (".", b"bwsp"): window, (".", b"icvl"): b"icnv"}
    expected.update({(name, b"Iloc"): place for name, place in ICONS.items()})
    assert records == expected, records
    assert layout == icon_view, layout
    # The picture is still the same file, on the same volume.
    now = Alias.for_file(picture)
    assert alias.target.cnid == now.target.cnid, "the picture is another file"
    assert alias.volume.creation_date == now.volume.creation_date, "the picture is on another volume"
    assert os.path.samefile(volume + os.fsdecode(alias.target.posix_path), picture), alias.target.posix_path


check() if "--check" in sys.argv else write()
