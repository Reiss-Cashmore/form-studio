#!/bin/sh
# PrusaSlicer's command line on a headless Pi, under a virtual X display. Only needed if /usr/bin/prusa-slicer refuses
# to slice without one; Form Studio's CI runs every slicer under Xvfb (.github/workflows/compat.yml). setup.sh installs
# this as ~/.local/bin/prusa-slicer-cli; name it in studio.toml ([slicer.prusa] app). From a wrapper the adapter cannot
# see the bundles shipped beside the real binary (form/adapters/common.py shipped_dirs follows the app's own path), so
# setup.sh copies them into ~/.config/PrusaSlicer/vendor, which the adapter reads first.
exec xvfb-run -a -s "-screen 0 1280x1024x24" /usr/bin/prusa-slicer "$@"
