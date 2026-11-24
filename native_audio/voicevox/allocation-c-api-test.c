// Run the real C API in a subprocess with a bounded, test-only allocation fault.
#include "voicevox_core.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <mach/mach.h>
extern void voicevox_test_fail_allocation(size_t size, size_t count);
extern size_t voicevox_test_allocation_hits(void);
static void ok(VoicevoxResultCode code) { if(code != VOICEVOX_RESULT_OK) { fprintf(stderr,"C_API_UNEXPECTED code=%d\n",code); exit(2); } }
static void memory(const char *stage) {
    task_vm_info_data_t vm = {0}; mach_msg_type_number_t n=TASK_VM_INFO_COUNT;
    if(task_info(mach_task_self(),TASK_VM_INFO,(task_info_t)&vm,&n)==KERN_SUCCESS)
        printf("C_API_MEMORY stage=%s footprint=%llu resident=%llu\n",stage,(unsigned long long)vm.phys_footprint,(unsigned long long)vm.resident_size);
}
int main(int argc,char **argv) {
    assert(argc==6 || argc==7); // mode, dictionary, VVM, entry bytes, WAV output
    const struct VoicevoxOnnxruntime *ort=NULL; struct OpenJtalkRc *jt=NULL; struct VoicevoxSynthesizer *synth=NULL;
    ok(voicevox_onnxruntime_init_once(&ort));
    ok(voicevox_open_jtalk_rc_new(argv[2],&jt));
    struct VoicevoxInitializeOptions options=voicevox_make_default_initialize_options();
    options.acceleration_mode=VOICEVOX_ACCELERATION_MODE_CPU; options.cpu_num_threads=1;
    ok(voicevox_synthesizer_new(ort,jt,options,&synth));
    struct VoicevoxVoiceModelFile *model=NULL; uint8_t id[16];
    ok(voicevox_voice_model_file_open(argv[3],&model)); voicevox_voice_model_file_id(model,&id);
    size_t bytes=(size_t)strtoull(argv[4],NULL,10);
    if(strcmp(argv[1],"fault")==0) {
        for(int attempt=0;attempt<3;attempt++) {
            memory("before_fault"); voicevox_test_fail_allocation(bytes,1);
            printf("ARM_FAULT bytes=%zu attempt=%d\n",bytes,attempt); fflush(stdout);
            VoicevoxResultCode code=voicevox_synthesizer_load_voice_model(synth,model,voicevox_make_default_load_voice_model_options());
            printf("FAULT_RETURN code=%d hits=%zu\n",code,voicevox_test_allocation_hits()); fflush(stdout);
            assert(code==VOICEVOX_RESULT_READ_ZIP_ENTRY_ERROR); assert(voicevox_test_allocation_hits()==1);
            assert(!voicevox_synthesizer_is_loaded_voice_model(synth,&id));
            voicevox_test_fail_allocation(0,0);
            voicevox_voice_model_file_delete(model); model=NULL;
            ok(voicevox_voice_model_file_open(argv[3],&model)); voicevox_voice_model_file_id(model,&id);
            memory("after_fault_cleanup");
        }
    }
    voicevox_test_fail_allocation(0,0);
    if(strcmp(argv[1],"invalid-entry")==0) {
        assert(argc==7);
        VoicevoxResultCode code=voicevox_synthesizer_load_voice_model(synth,model,voicevox_make_default_load_voice_model_options());
        printf("INVALID_ENTRY_RETURN code=%d\n",code);assert(code==VOICEVOX_RESULT_READ_ZIP_ENTRY_ERROR);
        assert(!voicevox_synthesizer_is_loaded_voice_model(synth,&id));
        voicevox_voice_model_file_delete(model);model=NULL;
        ok(voicevox_voice_model_file_open(argv[6],&model));voicevox_voice_model_file_id(model,&id);
    }
    if(strcmp(argv[1],"eof-growth")==0) voicevox_test_fail_allocation(bytes*2,1);
    ok(voicevox_synthesizer_load_voice_model(synth,model,voicevox_make_default_load_voice_model_options()));
    if(strcmp(argv[1],"eof-growth")==0) { assert(voicevox_test_allocation_hits()==0);printf("EOF_GROWTH_NOT_REQUESTED hits=0\n"); }
    voicevox_test_fail_allocation(0,0);
    assert(voicevox_synthesizer_is_loaded_voice_model(synth,&id)); memory("load_success");
    size_t n=0;uint8_t *wav=NULL;
    ok(voicevox_synthesizer_tts(synth,"窓のそばに読みかけの本があります。",2,voicevox_make_default_tts_options(),&n,&wav));
    assert(n>44 && memcmp(wav,"RIFF",4)==0);
    FILE *file=fopen(argv[5],"wb");assert(file);assert(fwrite(wav,1,n,file)==n);fclose(file);voicevox_wav_free(wav);
    ok(voicevox_synthesizer_unload_voice_model(synth,&id)); assert(!voicevox_synthesizer_is_loaded_voice_model(synth,&id));
    voicevox_voice_model_file_delete(model); voicevox_synthesizer_delete(synth);voicevox_open_jtalk_rc_delete(jt);
    memory("cleaned");printf("C_API_PASS wav_bytes=%zu\n",n);return 0;
}
