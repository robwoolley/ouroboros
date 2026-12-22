# ci_accounting.bbclass - leave next to each sstate archive in SSTATE_DIR what
# is needed to tell, after a build, where it came from and which layer it
# belongs to (ouroboros T5.3). Used by every CI build (ci/kas/mirrors.yml).
# ci/layers/meta-ros-ci/scripts/sstate-accounting.py reads the result.
#
#   <archive>.reused  a setscene task installed an archive that already existed
#                     or was just fetched. With a fetch over http (the Yocto
#                     CDN) this is the only trace; mirror_updates also uses it.
#   <archive>.layer   the layer (BBFILE_COLLECTIONS name) of the recipe
#
# Nothing here may change task signatures. The suffixes are no longer than
# ".siginfo", which sstate already allows for in its file name limit.

def ci_accounting_write(path, text, d):
    try:
        with open(path, "w") as f:
            f.write(text)
    except OSError as exc:
        bb.warn("ci_accounting: cannot write %s: %s" % (path, exc))

def ci_accounting_record_layer(d):
    layer = bb.utils.get_file_layer(d.getVar("FILE"), d) or "unknown"
    ci_accounting_write(d.getVar("SSTATE_PKG") + ".layer", layer + "\n", d)

# Runs from SSTATEPREINSTFUNCS, when a setscene task is about to unpack an
# archive.
python ci_accounting_mark_reused() {
    ci_accounting_write(d.getVar("SSTATE_PKG") + ".reused", "", d)
    ci_accounting_record_layer(d)
}

# Runs after a task that was really run has made (or kept) its archive.
python ci_accounting_mark_built() {
    if bb.utils.to_boolean(d.getVar("SSTATE_SKIP_CREATION")):
        return
    ci_accounting_record_layer(d)
}

# An event handler for the reason given in mirror_updates.bbclass.
addhandler ci_accounting_attach
ci_accounting_attach[eventmask] = "bb.event.RecipeTaskPreProcess"
python ci_accounting_attach() {
    d = e.data

    # Appended here because sstate.bbclass assigns the variable with "=".
    d.appendVar("SSTATEPREINSTFUNCS", " ci_accounting_mark_reused")
    for task in (d.getVar("SSTATETASKS") or "").split():
        postfuncs = (d.getVarFlag(task, "postfuncs") or "").split()
        if "sstate_task_postfunc" in postfuncs and "ci_accounting_mark_built" not in postfuncs:
            d.appendVarFlag(task, "postfuncs", " ci_accounting_mark_built")
            d.appendVarFlag(task, "vardepsexclude", " ci_accounting_mark_built")
}
