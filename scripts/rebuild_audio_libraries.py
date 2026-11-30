#!/usr/bin/env python3
"""Explicit, pinned audio-library preparation/build/vendor commands. Never run by normal patch.sh."""
import argparse, hashlib, json, os, pathlib, re, shutil, subprocess, sys, resource, struct, zipfile, urllib.request, tarfile, io
from audio_library_patches import apply, ROOT, LOCK
META=json.loads(LOCK.read_text())
SPEECHCPP_IOS_MIN='15.0'
def run(args,**kw): subprocess.run([str(x) for x in args],check=True,**kw)
def sha(p):return hashlib.sha256(pathlib.Path(p).read_bytes()).hexdigest()
def output(args,**kw):return subprocess.check_output([str(x) for x in args],text=True,**kw).strip()
def clone(path,component):
    spec=META['components'][component]
    if not path.exists():
        path.parent.mkdir(parents=True,exist_ok=True);run(['git','init',path]);run(['git','-C',path,'remote','add','origin',spec['url']]);run(['git','-c','credential.helper=','-C',path,'fetch','--depth=1','origin',spec['commit']]);run(['git','-C',path,'checkout','--detach','FETCH_HEAD'])
    if output(['git','-C',path,'rev-parse','HEAD'])!=spec['commit']:raise ValueError('unexpected source revision: '+component)
def stamp_voicevox(source):
    p=source/'Cargo.toml';s=p.read_text();s=s.replace('[workspace.package]\nversion = "0.0.0"','[workspace.package]\nversion = "0.17.0"');p.write_text(s)
    names=[]
    for c in (source/'crates').glob('*/Cargo.toml'):
        t=c.read_text()
        if re.search(r'^version\.workspace = true$',t,re.M): names.append(re.search(r'^name = "([^"]+)"',t,re.M)[1])
    p=source/'Cargo.lock';blocks=p.read_text().split('[[package]]')
    for i,b in enumerate(blocks):
        n=re.search(r'^name = "([^"]+)"',b,re.M)
        if n and n[1] in names:blocks[i]=b.replace('version = "0.0.0"','version = "0.17.0"',1)
    p.write_text('[[package]]'.join(blocks))
    for name in ['Cargo.toml','Cargo.lock']:
        if sha(source/name)!=META['voicevox_stamp'][name]:raise ValueError('unexpected stamped dependency lock: '+name)
def env_for(work,cmake):
    env=dict(os.environ);env['DEVELOPER_DIR']=env.get('DEVELOPER_DIR','/Applications/Xcode.app/Contents/Developer')
    if output(['xcodebuild','-version'],env=env).splitlines()!=['Xcode '+META['toolchains']['xcode'],'Build version '+META['toolchains']['xcode_build']]:raise ValueError('unexpected Xcode; review the build lock first')
    if output([cmake,'--version']).splitlines()[0]!='cmake version '+META['toolchains']['cmake']:raise ValueError('unexpected CMake; set CMAKE to the pinned native executable')
    env.update(CMAKE=str(cmake),CARGO_HOME=str(work/'toolchain/cargo'),RUSTUP_HOME=str(work/'toolchain/rustup'),VVCORE_BUILD_DOWNLOAD_AND_COPY_ORT='0',CARGO_PROFILE_C_API_STRIP='false',CARGO_PROFILE_C_API_DEBUG='1',IPHONEOS_DEPLOYMENT_TARGET='16.0')
    return env
def prepare_speechcpp(work):
    clone(work/'speech-lab/Vendor/speech.cpp','speechcpp')
    clone(work/'speech-lab/Vendor/speech.cpp/ggml','ggml')
    for component,path in [('speechcpp',work/'speech-lab/Vendor/speech.cpp'),('ggml',work/'speech-lab/Vendor/speech.cpp/ggml')]:
        print(json.dumps(apply(component,path)))
    version=(work/'speech-lab/Vendor/speech.cpp/VERSION').read_text().strip()
    if version!=META['speechcpp_version']:raise ValueError('unexpected speech.cpp version')

def prepare(work):
    clone(work/'voicevox_core','voicevox');clone(work/'speech-lab/Vendor/speech.cpp','speechcpp');clone(work/'speech-lab/Vendor/speech.cpp/ggml','ggml')
    for component,path in [('voicevox',work/'voicevox_core'),('speechcpp',work/'speech-lab/Vendor/speech.cpp'),('ggml',work/'speech-lab/Vendor/speech.cpp/ggml')]:print(json.dumps(apply(component,path)))
    stamp_voicevox(work/'voicevox_core')
    d=work/'speech-lab/Diagnostics';d.mkdir(parents=True,exist_ok=True)
    for name,expected in META['overlays'].items():
        p=ROOT/name
        if sha(p)!=expected:raise ValueError('diagnostic overlay checksum mismatch')
        shutil.copyfile(p,d/p.name)
    (work/'Frameworks').mkdir(parents=True,exist_ok=True)
def build_voicevox(work,cmake,jobs):
    prepare(work);source=work/'voicevox_core';apply('voicevox-test',source,reverse=True)
    env=env_for(work,cmake);cargo=work/'toolchain/cargo/bin/cargo'
    if not output([cargo,'+1.96.0','--version'],env=env).startswith('cargo 1.96.0 '):raise ValueError('unexpected cargo')
    original=ROOT/'NovelSpeaker/Vendor/VoicevoxCore';stage=work/'Frameworks/voicevox_core.xcframework'
    if stage.exists():shutil.rmtree(stage)
    shutil.copytree(original/'voicevox_core.xcframework',stage,symlinks=True)
    targets=[('aarch64-apple-ios','iphoneos','ios-arm64'),('aarch64-apple-ios-sim','iphonesimulator','ios-arm64_x86_64-simulator'),('x86_64-apple-ios','iphonesimulator','ios-arm64_x86_64-simulator')];built={}
    for target,sdk,slice_name in targets:
        ort=original/'voicevox_onnxruntime.xcframework'/slice_name/'voicevox_onnxruntime.framework/voicevox_onnxruntime'
        if sha(ort)!=META['ort_binary_sha256'][slice_name]:raise ValueError('ORT binary differs from pinned 1.23.2')
        alias=work/'ort'/target;alias.mkdir(parents=True,exist_ok=True);link=alias/'libonnxruntime.dylib'
        if link.is_symlink():link.unlink()
        if link.exists():raise ValueError('unexpected link alias')
        link.symlink_to(ort)
        e=dict(env,SDKROOT=output(['xcrun','--sdk',sdk,'--show-sdk-path'],env=env),RUSTFLAGS='-L native='+str(alias))
        run([cargo,'+1.96.0','build','--locked','-p','voicevox_core_c_api','--features','link-onnxruntime','--profile','c-api','--target',target,'-j',jobs],cwd=source,env=e)
        binary=source/'target'/target/'c-api/libvoicevox_core.dylib'
        if 'voicevox_test_' in output(['nm','-gU',binary]):raise ValueError('test allocator leaked into production')
        built[target]=binary
    for slice_name,targets in [('ios-arm64',['aarch64-apple-ios']),('ios-arm64_x86_64-simulator',['aarch64-apple-ios-sim','x86_64-apple-ios'])]:
        framework=stage/slice_name/'voicevox_core.framework';binary=framework/'voicevox_core'
        if len(targets)==1:shutil.copyfile(built[targets[0]],binary)
        else:run(['xcrun','lipo','-create',*[built[t] for t in targets],'-output',binary],env=env)
        run(['install_name_tool','-id','@rpath/voicevox_core.framework/voicevox_core',binary]);sig=framework/'_CodeSignature'
        if sig.exists():shutil.rmtree(sig)
        run(['codesign','--force','--sign','-',binary])
    record={'version':'0.17.0','source_commit':META['components']['voicevox']['commit'],'source_lock_sha256':sha(LOCK),'patches':[p['sha256'] for p in META['components']['voicevox']['patches']],'ort_version':'1.23.2','platforms_patched':['ios-arm64','ios-arm64_x86_64-simulator'],'macos_slice':'preserved upstream; not used by this iOS app','binaries':{s:sha(stage/s/'voicevox_core.framework/voicevox_core') for s in ['ios-arm64','ios-arm64_x86_64-simulator']}}
    (work/'Frameworks/voicevox-source-lock.json').write_text(json.dumps(record,indent=2)+'\n')
def build_speechcpp(work,cmake,jobs):
    prepare_speechcpp(work);env=env_for(work,cmake);env['IPHONEOS_DEPLOYMENT_TARGET']=SPEECHCPP_IOS_MIN;lab=work/'speech-lab';source=lab/'Vendor/speech.cpp';headers=lab/'build/headers';headers.mkdir(parents=True,exist_ok=True);shutil.copyfile(source/'include/speech.h',headers/'speech.h')
    for sdk in ['iphoneos','iphonesimulator']:
        build=lab/'build'/sdk
        run([cmake,'-S',source,'-B',build,'-DCMAKE_SYSTEM_NAME=iOS','-DCMAKE_OSX_SYSROOT='+sdk,'-DCMAKE_OSX_ARCHITECTURES=arm64','-DCMAKE_OSX_DEPLOYMENT_TARGET='+SPEECHCPP_IOS_MIN,'-DCMAKE_BUILD_TYPE=Release','-DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY','-DGGML_METAL=ON','-DGGML_METAL_TARGET_OS=ios','-DGGML_METAL_EMBED_LIBRARY=OFF','-DGGML_OPENMP=OFF','-DGGML_NATIVE=OFF'],env=env)
        run([cmake,'--build',build,'--target','speech-static','ggml-metal-lib','-j',jobs],env=env)
        libs=sorted(p for p in build.rglob('*.a') if p.name!='libSpeechRuntime.a');run(['xcrun','libtool','-static','-o',build/'libSpeechRuntime.a',*libs],env=env)
        dst=lab/'MetalResources'/sdk;dst.mkdir(parents=True,exist_ok=True)
        for file in (build/'bin').glob('*.metallib'):shutil.copyfile(file,dst/file.name)
    framework=lab/'Frameworks/SpeechRuntime.xcframework'
    if framework.exists():shutil.rmtree(framework)
    framework.parent.mkdir(parents=True,exist_ok=True)
    run(['xcodebuild','-create-xcframework','-library',lab/'build/iphoneos/libSpeechRuntime.a','-headers',headers,'-library',lab/'build/iphonesimulator/libSpeechRuntime.a','-headers',headers,'-output',framework],env=env)
    artifacts={str(p.relative_to(lab)):sha(p) for root in [framework,lab/'MetalResources'] for p in sorted(root.rglob('*')) if p.is_file()}
    record={'version':META['speechcpp_version'],'speech_commit':META['components']['speechcpp']['commit'],'ggml_commit':META['components']['ggml']['commit'],'patches':[p['file'] for k in ['speechcpp','ggml'] for p in META['components'][k]['patches']],'diagnostics_revision':'none','source_lock_sha256':sha(LOCK),'audio_semantics':'upstream '+META['speechcpp_version']+'; owned Metal partial-allocation failure cleanup only','artifacts':artifacts}
    (lab/'source-lock.json').write_text(json.dumps(record,indent=2)+'\n')

def vendor_speechcpp(work):
    lab=work/'speech-lab';record=json.loads((lab/'source-lock.json').read_text())
    if record['source_lock_sha256']!=sha(LOCK) or record['version']!=META['speechcpp_version']:raise ValueError('stale Irodori build')
    for component,key in [('speechcpp','speech_commit'),('ggml','ggml_commit')]:
        if record[key]!=META['components'][component]['commit']:raise ValueError('wrong Irodori source revision')
    artifacts=record.get('artifacts',{})
    required={'Frameworks/SpeechRuntime.xcframework/ios-arm64/libSpeechRuntime.a','Frameworks/SpeechRuntime.xcframework/ios-arm64-simulator/libSpeechRuntime.a','MetalResources/iphoneos/default.metallib','MetalResources/iphonesimulator/default.metallib'}
    if not required.issubset(artifacts):raise ValueError('missing Irodori artifacts')
    for name,expected in artifacts.items():
        path=lab/name
        if not path.resolve().is_relative_to(lab.resolve()) or sha(path)!=expected:raise ValueError('Irodori artifact checksum mismatch: '+name)
    if (lab/'Vendor/speech.cpp/include/speech.h').read_bytes()!=(ROOT/'NovelSpeaker/IrodoriSpeech.h').read_bytes():raise ValueError('speech public header changed')
    backup=work/'original-speech-vendor';backup.mkdir(exist_ok=True)
    target=ROOT/'NovelSpeaker/Vendor/SpeechCpp';runtime=ROOT/'NovelSpeaker/IrodoriRuntimeBuild.json'
    if not (backup/'SpeechCpp').exists():shutil.copytree(target,backup/'SpeechCpp',symlinks=True)
    if not (backup/'IrodoriRuntimeBuild.json').exists():shutil.copyfile(runtime,backup/'IrodoriRuntimeBuild.json')
    try:run(['bash',ROOT/'scripts/prepare_speechcpp_vendor.sh',lab])
    except BaseException:
        if target.exists():shutil.rmtree(target)
        shutil.copytree(backup/'SpeechCpp',target,symlinks=True);shutil.copyfile(backup/'IrodoriRuntimeBuild.json',runtime)
        raise

def test_voicevox(work,cmake,jobs):
    prepare(work);env=env_for(work,cmake);source=work/'voicevox_core';cargo=work/'toolchain/cargo/bin/cargo';evidence=work/'evidence';evidence.mkdir(exist_ok=True)
    env.pop('IPHONEOS_DEPLOYMENT_TARGET',None)
    env['SDKROOT']=output(['xcrun','--sdk','macosx','--show-sdk-path'],env=env)
    ort=work/'ort/macos';ort.mkdir(parents=True,exist_ok=True);name='libvoicevox_onnxruntime.1.23.2.dylib';library=ort/name
    if not library.exists():
        info=META['ort_host'];url='https://github.com/VOICEVOX/onnxruntime-builder/releases/download/voicevox_onnxruntime-1.23.2/'+info['asset']
        data=urllib.request.urlopen(url).read()
        if hashlib.sha256(data).hexdigest()!=info['archive_sha256']:raise ValueError('host ORT archive checksum mismatch')
        with tarfile.open(fileobj=io.BytesIO(data),mode='r:gz') as archive:
            matches=[x for x in archive.getmembers() if x.isfile() and x.name.endswith(name)]
            if len(matches)!=1:raise ValueError('unexpected ORT archive layout')
            library.write_bytes(archive.extractfile(matches[0]).read())
    if sha(library)!=META['ort_host']['library_sha256']:raise ValueError('unexpected host ORT library')
    alias=ort/'libonnxruntime.dylib'
    if not alias.exists():alias.symlink_to(name)
    env['RUSTFLAGS']='-L native='+str(ort)+' -C link-arg=-Wl,-rpath,'+str(ort)
    root=ROOT/'NovelSpeaker/Vendor/VoicevoxCore';vvm=root/'vvm/0.vvm';dictionary=root/'dict/open_jtalk_dic_utf_8-1.11'
    with zipfile.ZipFile(vvm) as archive:size=max(x.file_size for x in archive.infolist())
    binary=source/'target/c-api/libvoicevox_core.dylib';exe=work/'voicevox-allocation-c-api'
    resource.setrlimit(resource.RLIMIT_CORE,(0,0))
    def build():
        run([cargo,'+1.96.0','build','--locked','-p','voicevox_core_c_api','--features','link-onnxruntime,allocation-fault-test','--profile','c-api','-j',jobs],cwd=source,env=env)
        run(['xcrun','clang',ROOT/'native_audio/voicevox/allocation-c-api-test.c','-I',root/'voicevox_core.xcframework/ios-arm64/voicevox_core.framework/Headers','-L',binary.parent,'-lvoicevox_core','-Wl,-rpath,'+str(binary.parent),'-o',exe],env=env)
    def exercise(mode,name,fixture=vvm):
        e=dict(env,DYLD_LIBRARY_PATH=str(binary.parent)+':'+str(ort));wav=evidence/name
        with open(evidence/(name+'.log'),'w') as log:
            args=[str(exe),mode,str(dictionary),str(fixture),str(size),str(wav)]
            if mode=='invalid-entry':args.append(str(vvm))
            result=subprocess.run(args,env=e,stdout=log,stderr=subprocess.STDOUT,timeout=120)
        return result.returncode,wav
    try:
        apply('voicevox',source,reverse=True);apply('voicevox-test',source);build()
        result,before=exercise('normal','normal-before.wav')
        if result!=0:raise ValueError('baseline normal C API failed')
        red,_=exercise('fault','red.wav')
        if red!=-6:raise ValueError('baseline allocation did not reproduce SIGABRT')
        # Preserve and exercise the prior first-reserve-only patch stage as the EOF red.
        first=META['components']['voicevox']['patches'][0]
        run(['/usr/bin/patch','--batch','-F','0','-p1','-i',ROOT/first['file']],cwd=source)
        for name,expected in META['components']['voicevox']['states'][1]['files'].items():
            if sha(source/name)!=expected:raise ValueError('unexpected first-reserve stage')
        build();red_eof,_=exercise('eof-growth','red-eof.wav')
        if red_eof!=-6:raise ValueError('prior EOF growth did not reproduce SIGABRT')
        apply('voicevox',source);build();green,after=exercise('fault','normal-after-fault.wav')
        if green!=0 or sha(before)!=sha(after):raise ValueError('allocation error recovery or normal WAV regression')
        eof_green,eof_wave=exercise('eof-growth','normal-after-eof-fault.wav')
        if eof_green!=0 or sha(eof_wave)!=sha(before):raise ValueError('EOF allocation or audio regression')
        # Corrupt only the inference entry's declared size/CRC, retaining a valid ZIP/model manifest.
        with zipfile.ZipFile(vvm) as archive:
            info=max(archive.infolist(),key=lambda x:x.file_size);central_start=archive.start_dir
        invalid_results={}
        for kind in ['short','long','crc']:
            fixture=evidence/('invalid-entry-'+kind+'.vvm');shutil.copyfile(vvm,fixture)
            with fixture.open('r+b') as f:
                at=central_start
                while True:
                    f.seek(at);header=f.read(46)
                    if header[:4]!=b'PK\x01\x02':raise ValueError('invalid central directory')
                    name_len,extra_len,comment_len=struct.unpack_from('<HHH',header,28)
                    name=f.read(name_len).decode('utf-8')
                    if name==info.filename:break
                    at+=46+name_len+extra_len+comment_len
                value=(info.CRC ^ 1) if kind=='crc' else info.file_size+(-1 if kind=='short' else 1)
                for offset in [at+(16 if kind=='crc' else 24),info.header_offset+(14 if kind=='crc' else 22)]:
                    f.seek(offset);f.write(struct.pack('<I',value))
            code,wave=exercise('invalid-entry','after-invalid-'+kind+'.wav',fixture)
            if code!=0 or sha(wave)!=sha(before):raise ValueError('invalid entry rejection/retry failed: '+kind)
            invalid_results[kind]='error17 then original retry TTS matches'
        (evidence/'voicevox-green-result.json').write_text(json.dumps({'red_exit':red,'red_eof_exit':red_eof,'green_eof_exit':eof_green,'invalid_entry_cases':invalid_results,'exit':green,'repeated_failures':3,'expected_error_code':17,'retry_load_and_tts_success':True,'wave_bit_identical':True,'wav_sha256':sha(after),'fixture_sha256':sha(vvm)},indent=2)+'\n')
    finally:
        apply('voicevox',source);apply('voicevox-test',source,reverse=True)

def vendor(work):
    # Separate explicit command; no source patch application triggers a build or a copy.
    green=json.loads((work/'evidence/voicevox-green-result.json').read_text())
    if not green.get('wave_bit_identical') or green.get('exit')!=0:raise ValueError('run the C API red-green check before vendoring')
    record=json.loads((work/'Frameworks/voicevox-source-lock.json').read_text())
    if record['source_lock_sha256']!=sha(LOCK):raise ValueError('stale VOICEVOX build')
    stage=work/'Frameworks/voicevox_core.xcframework'
    for slice_name,expected in record['binaries'].items():
        if sha(stage/slice_name/'voicevox_core.framework/voicevox_core')!=expected:raise ValueError('VOICEVOX artifact checksum mismatch')
    lab=work/'speech-lab';speech=json.loads((lab/'source-lock.json').read_text())
    if speech['source_lock_sha256']!=sha(LOCK):raise ValueError('stale Irodori build')
    if (lab/'Vendor/speech.cpp/include/speech.h').read_bytes()!=(ROOT/'NovelSpeaker/IrodoriSpeech.h').read_bytes():raise ValueError('speech public header changed')
    target=ROOT/'NovelSpeaker/Vendor/VoicevoxCore/voicevox_core.xcframework';backup=work/'original-vendor/voicevox_core.xcframework';backup.parent.mkdir(parents=True,exist_ok=True)
    speech_target=ROOT/'NovelSpeaker/Vendor/SpeechCpp';speech_backup=backup.parent/'SpeechCpp';runtime=ROOT/'NovelSpeaker/IrodoriRuntimeBuild.json';runtime_backup=backup.parent/'IrodoriRuntimeBuild.json'
    if not backup.exists():shutil.copytree(target,backup,symlinks=True)
    if not speech_backup.exists():shutil.copytree(speech_target,speech_backup,symlinks=True)
    if not runtime_backup.exists():shutil.copyfile(runtime,runtime_backup)
    try:
        shutil.rmtree(target);shutil.copytree(stage,target,symlinks=True)
        shutil.copyfile(work/'Frameworks/voicevox-source-lock.json',target.parent/'source-lock.json')
        run(['bash',ROOT/'scripts/prepare_speechcpp_vendor.sh',lab])
    except BaseException:
        if target.exists():shutil.rmtree(target)
        shutil.copytree(backup,target,symlinks=True)
        if speech_target.exists():shutil.rmtree(speech_target)
        shutil.copytree(speech_backup,speech_target,symlinks=True);shutil.copyfile(runtime_backup,runtime)
        raise

def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('command',choices=['prepare','test-voicevox','build-voicevox','build-speechcpp','vendor-speechcpp','vendor']);p.add_argument('--work',required=True,type=pathlib.Path);p.add_argument('--cmake',default=os.environ.get('CMAKE','cmake'));p.add_argument('--jobs',default='2');a=p.parse_args();work=a.work.resolve()
    try:
        if a.command=='prepare':prepare(work)
        elif a.command=='test-voicevox':test_voicevox(work,a.cmake,a.jobs)
        elif a.command=='build-voicevox':build_voicevox(work,a.cmake,a.jobs)
        elif a.command=='build-speechcpp':build_speechcpp(work,a.cmake,a.jobs)
        elif a.command=='vendor-speechcpp':vendor_speechcpp(work)
        else:vendor(work)
    except (ValueError,subprocess.CalledProcessError) as e:p.exit(1,str(e)+'\n')
if __name__=='__main__':main()
