from pathlib import Path
import ctypes as C,array,wave,json,hashlib,time,os,argparse
p=argparse.ArgumentParser();p.add_argument('--library',required=True);p.add_argument('--model',required=True);p.add_argument('--metal-resources',required=True);p.add_argument('--voice-directory',required=True);p.add_argument('--output',required=True);p.add_argument('--chunks-json');a=p.parse_args()
b=Path(a.voice_directory);m=json.loads((b/'manifest.json').read_text());v=b/'default.voice.gguf';assert len(v.read_bytes())==m['voiceBytes'] and hashlib.sha256(v.read_bytes()).hexdigest()==m['voiceSHA256']
os.environ['GGML_METAL_PATH_RESOURCES']=a.metal_resources
lib=C.CDLL(a.library);P=C.c_void_p;I=C.c_int;S=C.c_char_p
for name,args,ret in [('speech_load_params_new',[C.POINTER(P)],I),('speech_load_params_set_device',[P,S],I),('speech_load_params_set_threads',[P,I],I),('speech_load_params_set_warmup',[P,I],I),('speech_load_params_free',[P],None),('speech_model_load',[S,P,C.POINTER(P)],I),('speech_model_free',[P],None),('speech_model_get_info',[P,C.POINTER(P)],I),('speech_model_info_sample_rate',[P],I),('speech_model_info_free',[P],None),('speech_voice_add',[P,S,S],I),('speech_request_new',[P,C.POINTER(P)],I),('speech_request_free',[P],None),('speech_request_set_text',[P,S],I),('speech_request_set_string',[P,I,S],I),('speech_request_set_int',[P,I,C.c_int64],I),('speech_last_error',[],S),('speech_version',[],S)]:
 f=getattr(lib,name);f.argtypes=args;f.restype=ret
CB=C.CFUNCTYPE(I,C.POINTER(C.c_float),C.c_size_t,P);lib.speech_synthesize.argtypes=[P,CB,P];lib.speech_synthesize.restype=I

def check(s):
 if s:raise RuntimeError(str(s)+': '+str(lib.speech_last_error()))
params=P();model=P();info=P();out=Path(a.output);out.mkdir(parents=True,exist_ok=True)
texts=json.loads(Path(a.chunks_json).read_text()) if a.chunks_json else ['窓のそばに読みかけの本があります。','今日は晴れです。明日は図書館に行きます。']
assert 1<=len(texts)<=4 and all(0<len(t)<=160 for t in texts)
rows=[];identity={'runtime':lib.speech_version().decode(),'librarySHA256':hashlib.sha256(Path(a.library).read_bytes()).hexdigest(),'modelName':Path(a.model).name,'modelBytes':Path(a.model).stat().st_size,'voiceSHA256':m['voiceSHA256'],'seed':1,'steps':4,'device':'gpu','threads':4}
try:
 check(lib.speech_load_params_new(C.byref(params)));check(lib.speech_load_params_set_device(params,b'gpu'));check(lib.speech_load_params_set_threads(params,4));check(lib.speech_load_params_set_warmup(params,0));check(lib.speech_model_load(a.model.encode(),params,C.byref(model)));check(lib.speech_model_get_info(model,C.byref(info)));sr=lib.speech_model_info_sample_rate(info);lib.speech_model_info_free(info);info=P();check(lib.speech_voice_add(model,b'builtin-v1',str(v).encode()))
 for index,text in enumerate(texts):
  req=P();samples=array.array('f');started=time.monotonic()
  @CB
  def receive(buf,n,_):
   if len(samples)+n>60*sr or time.monotonic()-started>120:return 1
   samples.frombytes(C.string_at(buf,n*4));return 0
  try:
   check(lib.speech_request_new(model,C.byref(req)));check(lib.speech_request_set_text(req,text.encode()));check(lib.speech_request_set_string(req,0,b'builtin-v1'));check(lib.speech_request_set_string(req,20,b''));check(lib.speech_request_set_int(req,2,1));check(lib.speech_request_set_int(req,6,4));check(lib.speech_synthesize(req,receive,None))
  finally:
   if req:lib.speech_request_free(req)
  pcm=array.array('h',(max(-32768,min(32767,round(x*32767))) for x in samples));f=out/('chunk-'+str(index)+'.wav')
  with wave.open(str(f),'wb') as wf:wf.setnchannels(1);wf.setsampwidth(2);wf.setframerate(sr);wf.writeframes(pcm.tobytes())
  lead=next((i for i,x in enumerate(pcm) if abs(x)>64),len(pcm));tail=next((i for i,x in enumerate(reversed(pcm)) if abs(x)>64),len(pcm));rows.append({'index':index,'characters':len(text),'frames':len(pcm),'sampleRate':sr,'durationSeconds':len(pcm)/sr,'leadingThresholdMs':lead*1000/sr,'trailingThresholdMs':tail*1000/sr,'thresholdPCM16':64,'file':f.name});print(json.dumps(rows[-1]),flush=True)
finally:
 if model:lib.speech_model_free(model)
 if params:lib.speech_load_params_free(params)
(out/'result.json').write_text(json.dumps({'identity':identity,'chunks':rows},indent=2))
