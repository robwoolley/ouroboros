# The vendor package asks for gz-transport 15.2.1 exactly, meta-ros has 15.2.0,
# so CMake built a second gz-transport inside do_compile, which fails to
# configure (T8.2). Ask for the recipe's version instead. Delete this once
# meta-ros has gz-transport 15.2.1.
#
# Recheck this at every meta-ros bump. The versioned file name and the patch
# stop the parse or do_patch only when the vendor package moves. If meta-ros
# adds gz-transport 15.2.1 while the vendor package stays at 0.3.7-1, nothing
# stops the parse, and EXACT 15.2.0 is refused late, in the build.

FILESEXTRAPATHS:prepend := "${THISDIR}/${BPN}:"
SRC_URI += "file://Use-gz-transport-15.2.0.patch"
