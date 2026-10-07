#!/usr/bin/env python3
"""Validate the two awk programs in scripts/11-transcode-verify.sh.

Two pieces of `11` carry real logic that can be exercised with no network, and
both answer silently when they are wrong.

1. THE CLASSIFIER. Its output is what the operator acts on -- the four answers
   (`done` / `pending(owner)` / `dup(a,b)` / `GAP(nobody)`) are what the whole
   script exists to produce. So it gets a fixture fleet and an INDEPENDENT
   reimplementation in Python: the expected counts are computed here, from the
   same inputs, by different code. Agreement is then evidence rather than a
   restatement.

2. THE DEDUP PROGRAM, which turns the raw `<size> <rel>` listing into out.u.
   It is four lines and it was WRONG in the shipped version: it used default-FS
   field splitting, so a rel containing a space kept only its first token. That
   is not cosmetic -- out.u is what the classifier's done test reads, so any
   output whose path contains a space read as never-done and as an orphan
   forever, however correctly it had been transcoded. The fixtures below pin the
   first-space split, and the case that would have caught it is "two rels
   sharing a first token stay two entries".

Run via scripts/test-transcode-verify.sh, or directly -- both programs are
extracted VERBATIM from the shipped script, so what is tested is what ships
(the rule item 45 arrived at).

Why this file is in the repo and not in /tmp: /tmp is tmpfs (item 24), and every
earlier harness on this project was lost that way (item 39).
"""
import hashlib
import os
import re
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "11-transcode-verify.sh")

RELS = [
    "ShowA/ep1.ts", "ShowA/ep2.ts", "Movies/film.ts",
    "ShowB/ep10.ts", "ShowB/ep11.ts", "ShowC/x.ts",
]


def extract_heredoc(name, tag):
    """Pull one `cat > "$T/<name>.awk" <<'<tag>'` body out of the shipped script.

    Extraction rather than restatement is the whole point (item 45): a refactor
    that renames the heredoc tag must break this suite loudly instead of making
    it pass by testing an empty string.
    """
    src = open(SCRIPT).read()
    pat = (r"cat > \"\$T/" + re.escape(name) + r"\.awk\" <<'" + tag
           + r"'\n(.*?)\n" + tag + r"\n")
    m = re.search(pat, src, re.S)
    if not m:
        sys.exit("!! could not extract the %s program from %s (heredoc tag %r)"
                 % (name, SCRIPT, tag))
    return m.group(1)


def md5(s):
    return hashlib.md5(s.encode()).hexdigest()


def outrel(rel):
    """The rel the worker WRITES for a given source rel: same stem, .mp4.

    This exists because its absence was a bug in this file. The fixture used to
    put the SOURCE rels into out.u, so the classifier's join (`rel in osz`) was
    an identity in every case here -- and the classifier's join was in fact
    broken, comparing `....ts` keys against a map keyed by `....mp4`. The suite
    agreed with it for the whole life of the defect, because both sides were
    restating one rule instead of one implementing and one checking it (item 45).

    So the relation is applied HERE, in the fixture, in the direction the worker
    applies it. A join that cannot undo it now fails a test instead of passing
    silently.
    """
    stem, _ = os.path.splitext(rel)
    return stem + ".mp4"


def residue(rel):
    # The worker's predicate, reimplemented independently: md5 of the path
    # RELATIVE to the recordings root, first 8 hex digits, as an integer.
    return int(md5(rel)[:8], 16)


def model(boxes, done, sizes, recent, claims, skips,
          minb, minrec, maxtry, incomplete):
    """The classifier's semantics, written independently of the awk."""
    n = dict(total=0, done=0, tiny=0, pend=0, exh=0, dup=0, gap=0,
             recent=0, unknown=0, lag=0, orphan=0)
    for rel in RELS:
        n["total"] += 1
        if rel in done:
            if sizes[rel] >= minb:
                n["done"] += 1
                continue
            n["tiny"] += 1
        r = residue(rel)
        owners = [h for (h, idx, total) in boxes if r % total == idx]
        if not owners:
            if incomplete > 0:
                n["unknown"] += 1
            elif rel in recent:
                n["recent"] += 1
            else:
                n["gap"] += 1
            continue
        if len(owners) > 1:
            n["dup"] += 1
            continue
        o = owners[0]
        if (o, rel) not in claims:
            n["lag"] += 1
            continue
        if md5(rel) in skips and skips[md5(rel)] >= maxtry:
            n["exh"] += 1
            continue
        n["pend"] += 1
    # An output whose source is gone is outside the universe of RELS entirely,
    # so it can only be listed as an output. Counting it here gives the orphan
    # test a fixture, which it never had -- the same reason its mirror-image
    # defect survived as long as the done defect did.
    for rel in done:
        if rel not in RELS:
            n["orphan"] += 1
    return n


def run(awk, tmp, boxes, done, sizes, recent, claims, skips,
        minb, minrec, maxtry, incomplete):
    def w(name, lines):
        p = os.path.join(tmp, name)
        open(p, "w").write("".join(l + "\n" for l in lines))
        return p

    keyf = w("key.u", ["%d %s %s" % (residue(r), md5(r), r) for r in RELS])
    # THE OUTPUT LISTING IS WRITTEN IN OUTPUT FORM. It used to be written from
    # RELS, i.e. with `.ts` paths, which made the classifier's join an identity
    # here and hid a join that could not match on a real tree. `sorted` over
    # `done` and not `RELS`: an output may exist for a source that is gone, and
    # that is the orphan case.
    outf = w("out.u", ["%d %s" % (sizes[r], outrel(r)) for r in sorted(done)])
    recf = w("recent.u", sorted(recent))
    ownf = w("params", ["%s|%s|%d|%d|15|1048576|3|/build/out|1" % (h, h, i, t)
                        for (h, i, t) in boxes])
    skipf = w("skip.u", ["%s %d" % (k, v) for k, v in skips.items()])
    clmf = w("claims.u", ["%s %s" % (h, r) for (h, r) in sorted(claims)])

    cls = os.path.join(tmp, "class")
    cnt = os.path.join(tmp, "counts")
    cmd = ["/usr/bin/awk",
           "-v", "keyf=" + keyf, "-v", "outf=" + outf, "-v", "recf=" + recf,
           "-v", "ownf=" + ownf, "-v", "skipf=" + skipf, "-v", "clmf=" + clmf,
           "-v", "minb=%d" % minb, "-v", "maxtry=%d" % maxtry,
           "-v", "incomplete=%d" % incomplete, "-v", "minrec=%d" % minrec,
           "-f", awk, "/dev/null"]
    with open(cls, "w") as o, open(cnt, "w") as e:
        p = subprocess.run(cmd, stdout=o, stderr=e)
    if p.returncode != 0:
        return None, open(cnt).read()
    vec = open(cnt).read().split()
    if len(vec) != 11:
        return None, "vector was %r" % vec
    names = ["total", "done", "tiny", "pend", "exh", "dup", "gap",
             "recent", "unknown", "lag", "orphan"]
    return dict(zip(names, [int(x) for x in vec])), open(cls).read()


def run_dedup(awk, lines):
    """Feed raw `<size> <rel>` lines in; read the deduped map back out."""
    p = subprocess.run(["/usr/bin/awk", "-f", awk],
                       input="".join(l + "\n" for l in lines),
                       capture_output=True, text=True)
    if p.returncode != 0:
        return None, p.stderr.strip()[:60]
    out = {}
    for l in p.stdout.splitlines():
        if not l.strip():
            continue
        sz, _, rel = l.partition(" ")
        out[rel] = int(sz)
    return out, ""


# The split must be on the FIRST space only, because a rel in this tree really
# does contain spaces. Case 2 is the regression guard: under default-FS
# splitting both of those rels collapse to the single key "Elokuva_", so the
# entry count is the assertion -- and a collapsed key still LOOKS like a path,
# which is why the shipped-before version reported truncated orphans instead of
# anything that read as a bug.
DEDUP_CASES = [
    ("plain space-free paths",
     ["100 a/b.ts", "200 c/d.ts"],
     {"a/b.ts": 100, "c/d.ts": 200}),

    ("two rels sharing a first token stay two entries",
     ["10 Elokuva_ 007 A.mp4", "20 Elokuva_ 007 B.mp4"],
     {"Elokuva_ 007 A.mp4": 10, "Elokuva_ 007 B.mp4": 20}),

    ("a real path with spaces survives whole",
     ["500 Elokuva_ 007 No Time to Die (16)"
      "/Elokuva_ 007 No Time to Die (16)_2026-09-17_22-05.mp4"],
     {"Elokuva_ 007 No Time to Die (16)"
      "/Elokuva_ 007 No Time to Die (16)_2026-09-17_22-05.mp4": 500}),

    ("the largest size wins across boxes",
     ["10 x/a.ts", "90 x/a.ts", "50 x/a.ts"],
     {"x/a.ts": 90}),

    ("the largest size wins with spaces present",
     ["10 Futurama/Futurama S01E01.mp4", "90 Futurama/Futurama S01E01.mp4"],
     {"Futurama/Futurama S01E01.mp4": 90}),

    ("a line with no space, and one with an empty path, are both skipped",
     ["", "42 z/q.ts", "7 "],
     {"z/q.ts": 42}),
]


BOTH = [("cubox-1", 0, 2), ("cubox-2", 1, 2)]
E1 = "ShowA/ep1.ts"
E2 = "ShowA/ep2.ts"
FI = "Movies/film.ts"
E10 = "ShowB/ep10.ts"
E11 = "ShowB/ep11.ts"
CX = "ShowC/x.ts"

CASES = [
    # name, boxes, done, sizes, recent, claims, skips, minb, minrec, maxtry, incomplete
    ("healthy: both boxes TOTAL=2, mixed states",
     BOTH, {E2}, {E2: 5000000, E10: 200},
     [], {("cubox-1", E2), ("cubox-1", FI), ("cubox-1", E10), ("cubox-2", E11)},
     {}, 1048576, 15, 3, 0),

    ("mismatched TOTALs with both > 1 leaves a GAP",
     [("cubox-1", 0, 3), ("cubox-2", 1, 2)], {}, {},
     [], {("cubox-1", E2), ("cubox-2", E11)}, {}, 1048576, 15, 3, 0),

    ("a single box with TOTAL>=2 owns only its own residue class",
     [("cubox-1", 0, 2)], {}, {},
     [], {("cubox-1", E2)}, {}, 1048576, 15, 3, 0),

    ("a lone box at TOTAL=1 owns everything, so nothing can be a GAP",
     [("cubox-1", 0, 1)], {}, {}, [], set(), {}, 1048576, 15, 3, 0),

    # The migration scenarios, which is what this script exists for. owns() is
    # `residue % TOTAL == MY_INDEX`, so TOTAL=1 owns a residue only at index 0.
    ("HALF MIGRATION, cubox-1 raised first: cubox-2 at TOTAL=1 owns nothing",
     [("cubox-1", 0, 2), ("cubox-2", 1, 1)], {}, {}, [], set(),
     {}, 1048576, 15, 3, 0),

    ("HALF MIGRATION, cubox-2 raised first: duplication, never a gap",
     [("cubox-1", 0, 1), ("cubox-2", 1, 2)], {}, {}, [], set(),
     {}, 1048576, 15, 3, 0),

    ("migration finished: both at 2 tiles every residue",
     BOTH, {}, {}, [], set(), {}, 1048576, 15, 3, 0),

    ("incomplete arithmetic turns a zero-owner file into unknown, never a GAP",
     [("cubox-2", 1, 2)], {}, {}, [], {("cubox-2", E11)},
     {}, 1048576, 15, 3, 1),

    ("recent defers a zero-owner file only when the arithmetic is complete",
     [("cubox-1", 0, 2)], {}, {}, [E1, E11, CX], {("cubox-1", E2)},
     {}, 1048576, 15, 3, 0),

    ("a done file needs no owner at all",
     [("cubox-1", 0, 2)],
     {E2, E1, E11, CX, FI, E10}, {r: 5000000 for r in RELS},
     [], set(), {}, 1048576, 15, 3, 1),

    ("exhausted beats pending, and only after the claim exists",
     BOTH, {}, {}, [],
     {("cubox-1", E2), ("cubox-1", FI), ("cubox-1", E10),
      ("cubox-2", E11), ("cubox-2", E1), ("cubox-2", CX)},
     {md5(E2): 3, md5(FI): 4, md5(E1): 1}, 1048576, 15, 3, 0),

    ("an undersized output is not done and falls through to the owner test",
     BOTH, {E2, FI}, {E2: 999999, FI: 1048576},
     [], {("cubox-1", E2), ("cubox-1", FI)}, {}, 1048576, 15, 3, 0),

    # Both boxes at TOTAL=2 tile every residue, so with nothing claimed every
    # file has exactly one owner and none is a GAP -- all six are lag. This case
    # was first named "every non-done file is a GAP or dup", which the assertion
    # below contradicts: a fixture whose name disagrees with what it checks is
    # read as documentation by the next person, so the name is the fix.
    ("both boxes tile, nothing claimed yet: all lag, never a GAP",
     BOTH, {}, {}, [], set(), {}, 1048576, 15, 3, 0),

    # The orphan case, which no fixture covered before -- the counter is printed
    # by `11` and reported to the operator, and until now nothing exercised it.
    # A done entry outside RELS is an output with no source: the source was
    # deleted or the tree moved. It is counted in orphan and NOT in total, which
    # is the partition rule the outer script asserts.
    ("an output whose source is gone is an orphan, and is outside total",
     BOTH, {"Gone/vanished.ts"}, {"Gone/vanished.ts": 5000000},
     [], set(), {}, 1048576, 15, 3, 0),
]


def main():
    if not os.path.exists(SCRIPT):
        sys.exit("!! %s not found" % SCRIPT)
    awkdir = tempfile.mkdtemp(prefix="clstest.")
    awk = os.path.join(awkdir, "classify.awk")
    body = extract_heredoc("classify", "CLA")
    open(awk, "w").write(body)
    # Prove the extraction is the classifier and not an empty match: a refactor
    # of `11` that renamed the heredoc tag would otherwise make this suite pass
    # by testing nothing (item 26 -- a check that cannot fail is worse than none).
    #
    # These markers are MEASURED out of the shipped awk, not guessed. The first
    # list named "counts", which is the outer script's temp filename and appears
    # nowhere in the program -- the guard then refused a perfectly good
    # extraction, which is the right failure direction and the wrong answer.
    for marker in ("GAP|%s|", "dup|%s|", "pending|%s",
                   "%d %d %d %d %d %d %d %d %d %d %d"):
        if marker not in body:
            sys.exit("!! extracted program does not look like the classifier "
                     "(no %r); did the heredoc tag change?" % marker)

    tmp = tempfile.mkdtemp(prefix="clstest.")
    bad = 0
    print("%-62s %s" % ("case", "verdict"))
    print("-" * 88)
    for (name, boxes, done, sizes, recent, claims, skips,
         minb, minrec, maxtry, incomplete) in CASES:
        want = model(boxes, done, sizes, recent, claims, skips,
                     minb, minrec, maxtry, incomplete)
        got, detail = run(awk, tmp, boxes, done, sizes, recent, claims, skips,
                          minb, minrec, maxtry, incomplete)
        if got is None:
            print("%-62s AWK FAILED: %s" % (name[:62], detail.strip()[:60]))
            bad += 1
            continue
        if got == want:
            print("%-62s ok   %s" % (name[:62], got))
        else:
            bad += 1
            print("%-62s MISMATCH" % name[:62])
            for k in sorted(want):
                if want[k] != got.get(k):
                    print("      %-8s expected %-5s got %s" % (k, want[k], got.get(k)))

    # The gap case must actually contain a gap, and the TOTAL=1 case must not --
    # otherwise the two rows above would agree on a classifier that never says GAP.
    print()
    g = run(awk, tmp, [("cubox-1", 0, 3), ("cubox-2", 1, 2)], {}, {}, [], set(),
            {}, 1048576, 15, 3, 0)[0]
    print("control: mismatched TOTALs produce gap=%d (must be > 0)" % g["gap"])
    if g["gap"] == 0:
        bad += 1
    c = run(awk, tmp, [("cubox-1", 0, 1)], {}, {}, [], set(),
            {}, 1048576, 15, 3, 0)[0]
    print("control: a lone TOTAL=1 box produces gap=%d (must be 0)" % c["gap"])
    if c["gap"] != 0:
        bad += 1

    # ---- the join across the extension change, which had NO check -----------
    #
    # This is the one that was missing, and its absence is why the defect lived.
    # Every fixture above writes its outputs in OUTPUT FORM (`.mp4`), so a
    # classifier that cannot cross the extension change reports done=0 and
    # orphans every output. It did exactly that on the live fleet -- 0 done, 18
    # orphans, exit 0, "Coverage is complete" -- while this suite passed, because
    # the fixture used to write out.u from the SOURCE rels and so tested a join
    # that was an identity. Item 45's rule is that a check is a restatement until
    # it is written by different code; this control is what makes the two halves
    # different code.
    #
    # Asserted on the ARITHMETIC rather than the full vector, so it keeps its
    # meaning as fixtures change: a transcoded file must read as done, and an
    # output with no source must read as an orphan.
    print()
    j = run(awk, tmp, BOTH, {E2, FI}, {E2: 5000000, FI: 4000000},
            [], {("cubox-1", E2), ("cubox-1", FI)}, {}, 1048576, 15, 3, 0)[0]
    print("control: outputs listed as .mp4 read as done=%d (must be 2), "
          "orphan=%d (must be 0)" % (j["done"], j["orphan"]))
    if j["done"] != 2 or j["orphan"] != 0:
        bad += 1
        print("      the join does not cross the .ts -> .mp4 extension change")
    o = run(awk, tmp, BOTH, {"Gone/vanished.ts"}, {"Gone/vanished.ts": 5000000},
            [], set(), {}, 1048576, 15, 3, 0)[0]
    print("control: an output whose source is gone gives orphan=%d (must be 1)"
          % o["orphan"])
    if o["orphan"] != 1:
        bad += 1

    # ---- the dedup program, which builds the out.u the classifier reads -----
    print()
    print("=== Output-listing dedup program (extracted verbatim)")
    print()
    ded = os.path.join(awkdir, "dedup.awk")
    dbody = extract_heredoc("dedup", "DEDUP")
    open(ded, "w").write(dbody)
    for marker in ('index($0, " ")', "substr($0, 1, p - 1)",
                   'printf "%d %s\\n", s[r], r'):
        if marker not in dbody:
            sys.exit("!! extracted program does not look like the dedup "
                     "program (no %r); did the heredoc tag change?" % marker)
    print("%-62s %s" % ("case", "verdict"))
    print("-" * 88)
    for dname, dlines, dwant in DEDUP_CASES:
        got, detail = run_dedup(ded, dlines)
        if got is None:
            print("%-62s AWK FAILED: %s" % (dname[:62], detail))
            bad += 1
            continue
        if got == dwant:
            print("%-62s ok   %d entr%s" % (dname[:62], len(got),
                                            "y" if len(got) == 1 else "ies"))
        else:
            bad += 1
            print("%-62s MISMATCH" % dname[:62])
            for k in sorted(set(dwant) | set(got)):
                if dwant.get(k) != got.get(k):
                    print("      %s\n        expected %s, got %s"
                          % (k[:70], dwant.get(k), got.get(k)))

    print()
    print("ALL CASES MATCH" if bad == 0 else "%d case(s) failed" % bad)
    return 1 if bad else 0


sys.exit(main())
