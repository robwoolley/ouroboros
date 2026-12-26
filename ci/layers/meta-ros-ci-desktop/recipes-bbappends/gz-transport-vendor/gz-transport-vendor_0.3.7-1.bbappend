# The vendor package asks for gz-transport 15.2.1 exactly, meta-ros has 15.2.0,
# so CMake built a second gz-transport inside do_compile, which fails to
# configure (T8.2). Ask for the recipe's version instead. Delete this once
# meta-ros has gz-transport 15.2.1; the versioned file name and the patch both
# stop the parse or do_patch when the vendor package moves.

FILESEXTRAPATHS:prepend := "${THISDIR}/${BPN}:"
SRC_URI += "file://Use-gz-transport-15.2.0.patch"
