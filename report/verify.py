"""SQLite experiment: run with Python 3, no external dependencies."""
import sqlite3
db = sqlite3.connect(':memory:', cached_statements=0)
print('SQLite', sqlite3.sqlite_version)
db.execute('CREATE TABLE annotations(id INTEGER PRIMARY KEY, attachment_id, user_id, group_id, page, anchor_hash, deleted_at)')
db.executemany('INSERT INTO annotations VALUES(?,?,1,NULL,?,?,?)',
    ((i+1,i//1000+1,i//10%100+1,str(i),1 if i%5==0 else None) for i in range(100000)))
db.execute('CREATE UNIQUE INDEX ux_annotation_anchor ON annotations (attachment_id,user_id,COALESCE(group_id,0),page,anchor_hash) WHERE deleted_at IS NULL')
q = 'SELECT id FROM annotations WHERE attachment_id=42 AND page=7 AND deleted_at IS NULL'
def measure():
    seen = 0
    def visit():
        nonlocal seen
        seen += 1
        return 0

    print(db.execute('EXPLAIN QUERY PLAN '+q).fetchall())
    db.set_progress_handler(visit,1)
    result = db.execute(q).fetchall()
    db.set_progress_handler(None,0)
    print(len(result),seen)
    return sorted(result)
before=measure()
db.execute('CREATE INDEX idx_annotations_attachment_page ON annotations (attachment_id,page) WHERE deleted_at IS NULL')
after=measure()
assert before==after
for group in [None,None,2,2]:
    try:
        db.execute("INSERT INTO annotations VALUES(NULL,42,1,?,7,'same',NULL)",(group,))
        print(group,'added')
    except sqlite3.IntegrityError:
        print(group,'duplicate')
db.execute("UPDATE annotations SET deleted_at=1 WHERE anchor_hash='same' AND group_id IS NULL")
db.execute("INSERT INTO annotations VALUES(NULL,42,1,NULL,7,'same',NULL)")
print('re-added')
