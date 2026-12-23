"""One NAS path comparison for authorization, erasure and recovery."""
import unicodedata


def folded(path):
    return unicodedata.normalize("NFC", path).casefold()


def parents(path):
    parts = folded(path).split("/")
    return ["."] + ["/".join(parts[:n]) for n in range(1, len(parts))]


def prune(db, folders, *, review=False, deleted=()):
    # PostgreSQL lower() depends on the cluster locale and does not casefold.
    rules = {folded(path) for path in folders}
    removed = {folded(path) for path in deleted}
    if not rules and not removed:
        return
    table = 'pg_temp.reviewed' if review else 'luma_ai.results_v1'
    if "." in rules:
        db.execute(f"DELETE FROM {table}")
        return
    with db.cursor(name="check_paths") as cursor:
        cursor.execute(f"SELECT DISTINCT path FROM {table}")
        while rows := cursor.fetchmany(4096):
            paths = [path for path, in rows if not path or folded(path) in removed or
                     not rules.isdisjoint(parents(path))]
            if paths:
                db.execute(f"DELETE FROM {table} WHERE path=ANY(%s) OR path IS NULL", (paths,))
