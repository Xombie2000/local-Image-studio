#!/usr/bin/env python3
"""Create an isolated copy of the current library once; never rewrite an existing preview."""
import json
from pathlib import Path
import shutil
import sqlite3

root = Path(__file__).resolve().parents[1] / '.preview-library'
if root.exists():
    raise SystemExit('Preview library already exists; keeping its assets and history.')
root.mkdir()
home = Path.home()
pairs = [(home/'Library/Application Support/Local Image Studio', root/'Support'),
         (home/'Pictures/Local Image Studio', root/'Pictures')]
for source, target in pairs:
    shutil.copytree(source, target)
source = sqlite3.connect(pairs[0][0]/'history.sqlite3')
target = sqlite3.connect(root/'Support/history.sqlite3')
source.backup(target)
source.close()
# All recorded paths must point at the copies before backend startup/migration.
for table in ('generations', 'projects', 'videos'):
    columns = [row[1] for row in target.execute(f'PRAGMA table_info({table})') if row[2].upper() == 'TEXT']
    for column in columns:
        for original, copied in pairs:
            target.execute(f'UPDATE {table} SET {column}=replace({column},?,?) WHERE {column} LIKE ?',
                           (str(original), str(copied), str(original)+'%'))
target.commit()
assert target.execute('PRAGMA integrity_check').fetchone()[0] == 'ok'
counts = {table: target.execute(f'SELECT COUNT(*) FROM {table}').fetchone()[0] for table in ('generations','projects')}
target.close()
(root/'preview.json').write_text(json.dumps({'source':str(pairs[0][0]),'counts':counts},indent=2))
print(root, counts)
