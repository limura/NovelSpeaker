#!/usr/bin/env python3
"""Apply pinned audio-library source patches; never download, build, or touch app data."""
import argparse, hashlib, json, os, pathlib, stat, subprocess, tempfile
ROOT=pathlib.Path(__file__).resolve().parent.parent
LOCK=ROOT/'native_audio/sources.lock.json'
def sha(data): return hashlib.sha256(data).hexdigest() if data is not None else None
def content(root,name):
    root=root.resolve()
    p=root/name
    if p.is_symlink() or not p.resolve().is_relative_to(root): raise ValueError('unsafe source path: '+name)
    return p.read_bytes() if p.exists() else None
def apply(component,source,reverse=False,verify=False):
    lock=json.loads(LOCK.read_text()); item=lock['components'][component]; source=pathlib.Path(source).resolve()
    commit=subprocess.check_output(['git','-C',str(source),'rev-parse','HEAD'],text=True).strip()
    if commit!=item['commit']: raise ValueError(component+': unexpected upstream revision')
    names=list(item['states'][0]['files'])
    for name in names:
        if pathlib.PurePosixPath(name).is_absolute() or '..' in pathlib.PurePosixPath(name).parts: raise ValueError('unsafe source name')
    before={name:content(source,name) for name in names}; hashes={n:sha(d) for n,d in before.items()}
    stages=[i for i,s in enumerate(item['states']) if s['files']==hashes]
    if len(stages)!=1: raise ValueError(component+': unknown or partially modified source; no files changed')
    current=stages[0]; target=0 if reverse else len(item['states'])-1
    for patch in item['patches']:
        if sha((ROOT/patch['file']).read_bytes())!=patch['sha256']: raise ValueError('patch checksum mismatch')
    if verify:
        if current!=target: raise ValueError(component+': required patch stage is not present')
        return {'component':component,'status':'verified','stage':item['states'][current]['name']}
    if current==target:return {'component':component,'status':'already_patched' if not reverse else 'already_upstream'}
    with tempfile.TemporaryDirectory(prefix='audio-patch-') as td:
        tmp=pathlib.Path(td)
        for name,data in before.items():
            if data is not None:(tmp/name).parent.mkdir(parents=True,exist_ok=True);(tmp/name).write_bytes(data)
        indices=range(current,target) if target>current else range(current-1,target-1,-1)
        for i in indices:
            command=['/usr/bin/patch','--batch','-F','0','-p1','-i',str(ROOT/item['patches'][i]['file'])]
            if target<current:command.append('--reverse')
            subprocess.run(command,cwd=tmp,check=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
            expected=item['states'][i+1 if target>current else i]['files']
            if {n:sha(content(tmp,n)) for n in names}!=expected:raise ValueError('patch postimage mismatch')
        after={n:content(tmp,n) for n in names}
    # Preflight finishes before publishing. Recheck to reject an overlapping source edit.
    if any(content(source,n)!=before[n] for n in names):raise ValueError('source changed during preflight')
    def write(name,data):
        path=source/name
        if data is None:
            if path.exists():path.unlink()
            return
        path.parent.mkdir(parents=True,exist_ok=True)
        mode=stat.S_IMODE(path.stat().st_mode) if path.exists() else 0o644
        fd,t=tempfile.mkstemp(prefix='.audio-patch-',dir=path.parent)
        try:
            with os.fdopen(fd,'wb') as f:f.write(data)
            os.chmod(t,mode);os.replace(t,path)
        finally:
            if os.path.exists(t):os.unlink(t)
    changed=[]
    try:
        for n in names:
            if after[n]!=before[n]:write(n,after[n]);changed.append(n)
    except BaseException:
        for n in changed:write(n,before[n])
        raise
    return {'component':component,'status':'applied','stage':item['states'][target]['name']}
def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('component',choices=json.loads(LOCK.read_text())['components']);p.add_argument('source');p.add_argument('--reverse',action='store_true');p.add_argument('--verify',action='store_true');a=p.parse_args()
    try: print(json.dumps(apply(a.component,a.source,a.reverse,a.verify)))
    except (ValueError,subprocess.CalledProcessError) as e:p.exit(1,str(e)+'\n')
if __name__=='__main__':main()
