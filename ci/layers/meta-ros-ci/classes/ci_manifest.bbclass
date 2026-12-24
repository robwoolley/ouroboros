# ci_manifest.bbclass - list the sstate archive name of every task in the task
# graph that has a setscene variant, whether the build restores it, builds it
# or does not need it (ouroboros T7.1, D38). Added by ci/kas/manifest.yml.
#
# Output: ${TOPDIR}/ci-manifest/names.tsv, appended to by every bitbake run in
# that TOPDIR; whoever reads it removes or moves it between runs. Fields are
# separated by tabs; a run's records are:
#
#   begin      <tasks>                      once, when the graph is prepared
#   initial    <tid>  <name>                one per task, before the build
#   started    <tid>  <name>                as each of those tasks starts
#   final      <tid>  <name>                one per task, after the build
#   completed  <failures> <interrupted> <tasks>   last line of the run
#   error      <what>                       the list cannot be trusted
#
# <name> is the archive's path relative to SSTATE_DIR. Unihashes can change
# during a build (hash equivalence), so only "final" has the names the build
# ended with.
#
# "completed" means bitbake reached its BuildCompleted event, not that the
# build succeeded: check bitbake's exit code too.
#
# The names are made the way sstate_checkhashes (oe-core, sstate.bbclass) makes
# them, from bitbake internals; recheck this file when either lock is bumped.
# An event handler is not part of any task signature.

addhandler ci_manifest_handler
ci_manifest_handler[eventmask] = "bb.event.DepTreeGenerated bb.runqueue.sceneQueueTaskStarted bb.runqueue.runQueueTaskStarted bb.event.BuildCompleted"

def ci_manifest_lines(phase, tids, d):
    siggen = bb.parse.siggen
    lines = []
    for tid in tids:
        (mc, fn, taskname, taskfn) = bb.runqueue.split_tid_mcfn(tid)
        split = siggen.lockedhashfn[taskfn].split(" ")
        spec, task = split[1], taskname[3:]
        extrapath = d.getVar("NATIVELSBSTRING") + "/" if split[0] == "True" else ""
        if task in ["fetch", "unpack", "patch", "populate_lic", "preconfigure"] and split[2]:
            spec, extrapath = split[2], ""
        name = extrapath + generate_sstatefn(spec, siggen.unihash[tid], task, False, d)
        lines.append("%s\t%s\t%s\n" % (phase, tid, name))
    return lines

# Nothing in here may fail the build: a manifest is worth less than the build.
# Any problem becomes an "error" record, and the list is then rejected.
python ci_manifest_handler() {
    import os

    path = os.path.join(d.getVar("TOPDIR"), "ci-manifest", "names.tsv")
    try:
        tasks = bb.parse.siggen.setscenetasks
        if isinstance(e, bb.event.DepTreeGenerated):
            lines = ["begin\t%d\n" % len(tasks)]
            lines += ci_manifest_lines("initial", sorted(tasks), e.data)
        elif isinstance(e, bb.event.BuildCompleted):
            lines = ci_manifest_lines("final", sorted(tasks), e.data)
            lines.append("completed\t%d\t%d\t%d\n" % (e._failures, e._interrupted, len(tasks)))
        else:
            tid = e.taskfile + ":" + e.taskname.replace("_setscene", "")
            if tid not in tasks:
                return
            lines = ci_manifest_lines("started", [tid], e.data)
        bb.utils.mkdirhier(os.path.dirname(path))
        with open(path, "a") as f:
            f.write("".join(lines))
    except Exception as exc:
        bb.warn("ci_manifest: the task list is incomplete: %r" % exc)
        try:
            bb.utils.mkdirhier(os.path.dirname(path))
            with open(path, "a") as f:
                # A newline first, in case a write stopped part way.
                f.write("\nerror\t%s\n" % type(exc).__name__)
        except Exception:
            pass
}
