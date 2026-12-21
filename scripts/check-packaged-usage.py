"""Run identical upgrade and report fixtures against either extracted application."""
from datetime import datetime, timedelta
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile

bundle = Path(sys.argv[1]).resolve()
windows = sys.platform == "win32"
helper = bundle / ("runtime/usage-core.exe" if windows else "Contents/MacOS/usage-core")
with tempfile.TemporaryDirectory() as tmp:
    home = Path(tmp)
    db = home / "history.sqlite3"
    now = datetime.now().astimezone()
    today = now.date().isoformat()
    env = dict(os.environ, HOME=tmp, USERPROFILE=tmp, CFFIXED_USER_HOME=tmp,
               CODEX_HOME=str(home / ".codex"), CLAUDE_CONFIG_DIR=str(home / ".claude"),
               GROK_HOME=str(home / ".grok"), XDG_DATA_HOME=str(home / ".local/share"))
    with sqlite3.connect(db) as conn:
        conn.execute("""CREATE TABLE usage_event(id BLOB PRIMARY KEY, day TEXT NOT NULL,
                     model TEXT NOT NULL,total INTEGER NOT NULL,cache_read INTEGER NOT NULL) WITHOUT ROWID""")
        conn.execute("INSERT INTO usage_event VALUES(?,?,?,?,?)",
                     (hashlib.sha256(b"claude/replay").digest(), today, "deepseek-fixture", 15, 4))
        conn.execute("INSERT INTO usage_event VALUES(?,?,?,?,?)",
                     (hashlib.sha256(b"archived").digest(), (now.date()-timedelta(days=40)).isoformat(), "grok-fixture", 9, 0))
    conn.close()
    log = home / ".claude/projects/demo/session.jsonl"
    log.parent.mkdir(parents=True)
    def message(key):
        return json.dumps({"timestamp":now.isoformat(), "type":"assistant", "message":{
            "id":key, "model":"deepseek-fixture", "usage":{"input_tokens":11, "cache_read_input_tokens":4}}})
    log.write_text("\n".join([message("replay"), message("new"), message("new")]), encoding="utf-8")

    def run(*args):
        return subprocess.check_output(args, env=env, encoding="utf-8")

    def report(mode):
        return json.loads(run(helper, "-mode", mode, "-home", tmp, "-db", db))

    first = report("sync")
    assert first["issues"] == []
    assert first["periods"]["all"]["summary"]["all"]["total"] == 39
    assert first["periods"]["month"]["summary"]["DeepSeek"]["cacheRead"] == 8
    assert first["days"][today]["DeepSeek"]["models"] == [{"model":"deepseek-fixture", "total":30, "cacheRead":8}]
    assert report("sync") == first
    if windows:
        snapshot = run(bundle / "runtime/python.exe", "-c",
                       "import json,sys; from usage import read_report; print(json.dumps(read_report('history',sys.argv[1])))", db)
        assert json.loads(snapshot) == first
    else:
        text = run(bundle / "Contents/MacOS/Perch", "--usage-today")
        assert "deepseek-fixture 30" in text, text
    log.unlink()
    assert report("history") == first
print("Packaged adapter, legacy SQLite history, repeated imports, service and period totals passed.")
