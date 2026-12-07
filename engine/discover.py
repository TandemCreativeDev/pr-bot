"""Filters gh PR JSON (stdin) into the review queue and prints one line per PR. Called by sweep.sh.

Usage: discover.py <state dir> <my login> <explicit 0|1> <my-reviews.json> <since or ""> <followups 0|1>

Skipped always: a PR I hold a pending review on (GitHub allows one per user), and one whose current head I reviewed.
Skipped unless named: drafts, my own PRs, forks (their code would run with these credentials), PRs labelled
no-ai-review, PRs opened before <since>, and PRs I reviewed at an earlier head, unless <followups> is 1: the list
then holds only PRs that request my review, so one I reviewed before asks again after a push, and is queued as a
follow-up that resumes its review session when the session is still here.
"""

import json
import os
import sys

prs = json.load(sys.stdin)
state, me, explicit, since = sys.argv[1], sys.argv[2], sys.argv[3] == "1", sys.argv[5]
followups = sys.argv[6] == "1"
my_reviews = json.load(open(sys.argv[4]))
supabase = os.path.isfile("supabase/config.toml")


def posted_sha(n):
    path = os.path.join(state, str(n), "posted.json")
    return json.load(open(path)).get("sha") if os.path.isfile(path) else None


def skip_reason(pr, mine):
    head = pr["headRefOid"]
    if mine.get("pending"):
        return "you hold a pending review on it"
    if head in (posted_sha(pr["number"]), mine.get("reviewed_sha")):
        return "already reviewed at this head"
    if explicit:
        return None
    if pr["isDraft"]:
        return "draft"
    if pr["author"]["login"] == me:
        return "your own PR"
    if pr["isCrossRepository"]:
        return "from a fork"
    if "no-ai-review" in {label["name"] for label in pr["labels"]}:
        return "labelled no-ai-review"
    if since and pr["createdAt"] < since:
        return f"opened before SINCE ({since})"
    if mine.get("reviewed_sha") and not followups:
        return "reviewed before: follow-ups are yours"
    return None


def has_session(n):
    run = os.path.join(state, str(n))
    return os.path.isfile(os.path.join(run, "session.id")) and os.path.isdir(os.path.join(run, "wt"))


def touches_schema(pr):
    return supabase and any(
        f["path"].startswith(("supabase/migrations/", "supabase/seed")) or f["path"] == "supabase/config.toml"
        for f in pr["files"]
    )


queue = []
for pr in sorted(prs, key=lambda p: p["number"]):
    n, title = pr["number"], pr["title"]
    reason = skip_reason(pr, my_reviews.get(str(n), {}))
    if reason:
        print(f"skip #{n} {title} ({reason})")
        continue
    mig = touches_schema(pr)
    followup = followups and bool(my_reviews.get(str(n), {}).get("reviewed_sha")) and has_session(n)
    queue.append({"number": n, "title": title, "url": pr["url"], "sha": pr["headRefOid"],
                  "head": pr["headRefName"], "base": pr["baseRefName"], "mig": mig,
                  "mode": "followup" if followup else "review"})
    print(f"queue #{n}{' MIG' if mig else ''}{' FOLLOWUP' if followup else ''} {title}")

with open(os.path.join(state, "queue.json"), "w") as f:
    json.dump(queue, f, indent=2)
print(f"DISCOVER PASS ({len(queue)} queued, {sum(q['mig'] for q in queue)} with migrations)")
