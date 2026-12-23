# mirror_updates.bbclass - copy each finished sstate object and download to a
# separate directory (the "outbox") during a build. A host script uploads the
# outbox to S3 (ouroboros D27); the build itself needs no credentials.
#
# Ported from OE4T tegra-demo-distro,
#   https://github.com/OE4T/tegra-demo-distro
#   layers/meta-demo-ci/classes/mirror_updates.bbclass
#   commit ad12f2bec14dcd74a6082f91293735e59cc83662
# Copyright (c) 2020, Matthew Madison and the OE4T contributors
# SPDX-License-Identifier: MIT (text in ../COPYING.MIT)
#
# Changes from upstream: file:// only (no s3://, no oeaws); copies go to a
# temporary name and are renamed, without lock files; .siginfo is written
# before its archive; sstate objects fetched from a mirror are not copied; an
# unusable target directory is an error instead of a warning; the .reused
# marker is made by ci_accounting.bbclass; gitsm submodules, the uninative
# tarball and shallow tarballs are copied too.
#
# To update the downloads outbox, set
#   UPDATE_DOWNLOADS_MIRROR = "1"
#   DOWNLOADS_MIRROR_URL = "file:///path/to/existing/directory"
# and BB_GENERATE_MIRROR_TARBALLS = "1" so that SCM repositories are copied too.
#
# To update the shared state outbox, set
#   UPDATE_SSTATE_MIRROR = "1"
#   SSTATE_MIRROR_URL = "file:///path/to/existing/directory"
#
# Files appear under the target directory with the same relative path they
# have under SSTATE_DIR or DL_DIR, always as real copies. Names starting with
# ".tmp-" are copies in progress (or left by a killed build) and must be
# ignored. Files whose names the host uploader (ci/scripts/cache-sync.py) would
# reject or skip are left out with a warning.

# Makes the .reused marker that sstate_mirror_update relies on.
inherit ci_accounting

UPDATE_DOWNLOADS_MIRROR ?= "0"
DOWNLOADS_MIRROR_URL ??= ""
UPDATE_SSTATE_MIRROR ?= "0"
SSTATE_MIRROR_URL ??= ""

def mirror_update_name_ok(relpath):
    """Whether the host uploader accepts this path (ci/scripts/cache-sync.py)."""
    import re
    parts = relpath.split("/")
    # Its limits: 16 directory levels, and 1024 characters for the S3 key,
    # which has a short prefix in front of this path.
    if len(parts) > 17 or len(relpath) > 960:
        return False
    return all(re.fullmatch(r"[A-Za-z0-9._+:,=@%~-]+", part)
               and not part.startswith(".")
               and not part.endswith((".lock", ".tmp", ".part"))
               for part in parts)

def mirror_update_copy(src, outdir, relpath):
    """Copy src to outdir/relpath so that it is only ever seen complete.

    Returns False, having warned, if relpath is a name the uploader refuses.
    """
    import os, shutil, tempfile
    if not mirror_update_name_ok(relpath):
        bb.warn("mirror_updates: not copying %r: the uploader does not accept this name" % relpath)
        return False
    dst = os.path.join(outdir, relpath)
    dstdir = os.path.dirname(dst)
    bb.utils.mkdirhier(dstdir)
    # The temporary name does not include the target name: sstate file names
    # are already close to the 255 byte limit.
    fd, tmp = tempfile.mkstemp(prefix=".tmp-", dir=dstdir)
    os.close(fd)
    try:
        shutil.copyfile(src, tmp)
        os.chmod(tmp, 0o664)
        os.rename(tmp, dst)
    finally:
        if os.path.lexists(tmp):
            os.unlink(tmp)
    return True

def mirror_update_download(localfile, outdir, dl_dir):
    """Copy a file under DL_DIR into the downloads outbox."""
    import os
    # Only files are copied, not directories. A symlink is something fetched
    # from a file:// mirror, so it is already there.
    if not os.path.isfile(localfile) or os.path.islink(localfile):
        return
    relpath = os.path.relpath(localfile, dl_dir)
    if relpath.split(os.sep)[0] == os.pardir:
        return
    mirror_update_copy(localfile, outdir, relpath)

python downloads_mirror_update() {
    import os, urllib.parse

    src_uri = (d.getVar("SRC_URI") or "").split()
    if not src_uri:
        return

    outdir = urllib.parse.urlparse(d.getVar("DOWNLOADS_MIRROR_URL")).path
    dl_dir = d.getVar("DL_DIR")
    try:
        fetcher = bb.fetch2.Fetch(src_uri, d)
    except Exception as exc:
        bb.warn("mirror_updates: not copying downloads: %s" % exc)
        return

    for url in src_uri:
        # file:// entries are not downloads
        if urllib.parse.urlparse(url).scheme == "file":
            continue
        try:
            ud = fetcher.ud[url]
        except Exception as exc:
            bb.warn("mirror_updates: error copying download for %s: %s" % (url, exc))
            continue
        uds = [ud]
        try:
            # A gitsm URL also stands for its submodules, nested ones too,
            # each with a mirror tarball of its own.
            uds += ud.method.implicit_urldata(ud, d)
        except Exception as exc:
            bb.warn("mirror_updates: not copying the submodules of %s: %s" % (url, exc))
        for ud in uds:
            try:
                if ud.type == "file":
                    continue
                # An SCM URL names the tarballs bitbake asks a mirror for: with
                # BB_GIT_SHALLOW the gitshallow_ one, then the full one. Copy
                # each that is here; its localpath is a clone directory.
                if ud.mirrortarballs:
                    localfiles = [os.path.join(dl_dir, name) for name in ud.mirrortarballs]
                    # A symlink counts: the mirror has that one already.
                    if not any(os.path.exists(f) for f in localfiles):
                        bb.warn("mirror_updates: no tarball to copy for %s" % ud.url)
                else:
                    ud.setup_localpath(d)
                    localfiles = [ud.localpath]
                for localfile in localfiles:
                    mirror_update_download(localfile, outdir, dl_dir)
            except Exception as exc:
                bb.warn("mirror_updates: error copying download for %s: %s" % (ud.url, exc))
}

# uninative.bbclass fetches its tarball outside any do_fetch. It looks for it
# in a premirror under uninative/<checksum>/, the layout it has in DL_DIR.
addhandler uninative_mirror_update
uninative_mirror_update[eventmask] = "bb.event.BuildCompleted"
python uninative_mirror_update() {
    import os, urllib.parse

    if not bb.utils.to_boolean(e.data.getVar("UPDATE_DOWNLOADS_MIRROR")):
        return
    chksum = e.data.getVarFlag("UNINATIVE_CHECKSUM", e.data.getVar("BUILD_ARCH"))
    tarballdir = e.data.getVar("UNINATIVE_DLDIR")
    if not chksum or not tarballdir:
        return
    localfile = os.path.join(tarballdir, chksum, e.data.getVar("UNINATIVE_TARBALL"))
    outdir = urllib.parse.urlparse(e.data.getVar("DOWNLOADS_MIRROR_URL")).path
    try:
        mirror_update_download(localfile, outdir, e.data.getVar("DL_DIR"))
    except OSError as exc:
        bb.warn("mirror_updates: error copying %s: %s" % (localfile, exc))
}

python sstate_mirror_update() {
    import os, urllib.parse

    if bb.utils.to_boolean(d.getVar("SSTATE_SKIP_CREATION")):
        return

    sstatepkg = d.getVar("SSTATE_PKG")
    # sstate keeps an archive that already exists, so this task may not have
    # made this one. Skip an archive fetched from a file:// mirror (a symlink)
    # and one that a setscene task installed (marked .reused), which is
    # the only trace of a fetch from an http mirror such as the Yocto CDN
    # (ci_accounting.bbclass).
    if os.path.islink(sstatepkg) or os.path.exists(sstatepkg + ".reused"):
        return

    outdir = urllib.parse.urlparse(d.getVar("SSTATE_MIRROR_URL")).path
    pkgname = d.getVar("SSTATE_PKGNAME")
    try:
        # .siginfo first: an archive is then never present without it.
        if mirror_update_copy(sstatepkg + ".siginfo", outdir, pkgname + ".siginfo"):
            mirror_update_copy(sstatepkg, outdir, pkgname)
    except OSError as exc:
        bb.warn("mirror_updates: error copying %s: %s" % (sstatepkg, exc))
}

# Fail early and once, rather than finish a build that wrote nothing.
addhandler mirror_updates_check
mirror_updates_check[eventmask] = "bb.event.ConfigParsed"
python mirror_updates_check() {
    import os, urllib.parse

    for enable, urlvar in (("UPDATE_DOWNLOADS_MIRROR", "DOWNLOADS_MIRROR_URL"),
                           ("UPDATE_SSTATE_MIRROR", "SSTATE_MIRROR_URL")):
        if not bb.utils.to_boolean(e.data.getVar(enable)):
            continue
        url = e.data.getVar(urlvar) or ""
        parsed = urllib.parse.urlparse(url)
        if parsed.scheme != "file" or parsed.netloc or not parsed.path.startswith("/"):
            bb.fatal("mirror_updates: %s must be file:///absolute/path, not '%s'" % (urlvar, url))
        if not os.path.isdir(parsed.path) or not os.access(parsed.path, os.W_OK | os.X_OK):
            bb.fatal("mirror_updates: %s is set but %s is not a writable directory" % (urlvar, parsed.path))
}

# Attach the copies to the tasks. This is an event handler and not an anonymous
# function (upstream) because sstate.bbclass adds sstate_task_postfunc in its
# own anonymous function, which runs after ours when sstate is inherited after
# this class, as it is with oe-core's INHERIT order. This event fires after all
# anonymous functions and before the task signatures are computed.
# The vardepsexclude entries keep these functions out of task signatures, so
# builds with and without this class share sstate.
addhandler mirror_updates_attach
mirror_updates_attach[eventmask] = "bb.event.RecipeTaskPreProcess"
python mirror_updates_attach() {
    d = e.data

    if bb.utils.to_boolean(d.getVar("UPDATE_DOWNLOADS_MIRROR")):
        postfuncs = (d.getVarFlag("do_fetch", "postfuncs") or "").split()
        if "downloads_mirror_update" not in postfuncs:
            d.appendVarFlag("do_fetch", "postfuncs", " downloads_mirror_update")
            d.appendVarFlag("do_fetch", "vardepsexclude", " downloads_mirror_update")

    if bb.utils.to_boolean(d.getVar("UPDATE_SSTATE_MIRROR")):
        for task in (d.getVar("SSTATETASKS") or "").split():
            postfuncs = (d.getVarFlag(task, "postfuncs") or "").split()
            if "sstate_task_postfunc" in postfuncs and "sstate_mirror_update" not in postfuncs:
                d.appendVarFlag(task, "postfuncs", " sstate_mirror_update")
                d.appendVarFlag(task, "vardepsexclude", " sstate_mirror_update")
}
