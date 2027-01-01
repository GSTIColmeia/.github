"""Disposable delivery adapter: exact bytes, monotonic order, idempotence and rollback."""
import hashlib,json,os,pathlib,tempfile

def sha256(data): return hashlib.sha256(data).hexdigest()

def atomic(path,data):
    with tempfile.NamedTemporaryFile(dir=path.parent,delete=False) as f:
        f.write(data)
        name=f.name
    os.replace(name,path)

def deliver(root,sequence,sha,artifact,digest,health):
    root=pathlib.Path(root)
    root.mkdir(parents=True,exist_ok=True)
    if sha256(artifact)!=digest: raise ValueError("artifact digest mismatch")
    state=root/"release.json"; content=root/"app.js"
    previous=json.loads(state.read_text()) if state.exists() else None
    old=content.read_bytes() if content.exists() else None
    if previous:
        if sequence==previous["sequence"] and sha==previous["sha"] and digest==previous["digest"]: return "already-deployed"
        if sequence<=previous["sequence"]: raise ValueError("obsolete delivery")
    atomic(content,artifact)
    if not health(content):
        if old is None: content.unlink()
        else: atomic(content,old)
        return "rolled-back"
    atomic(state,json.dumps({"sequence":sequence,"sha":sha,"digest":digest}).encode())
    return "deployed"

