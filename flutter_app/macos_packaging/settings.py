import os

app = defines["app"]
files = [app]
symlinks = {"Applications": "/Applications"}
background = os.path.join(defines["assets"], "background.png")
window_rect = ((180, 160), (660, 420))
icon_locations = {"PolyMusic.app": (166, 207), "Applications": (494, 207)}
icon_size = 100
text_size = 13
show_toolbar = False
show_status_bar = False
show_pathbar = False
show_sidebar = False
default_view = "icon-view"
format = "UDZO"
