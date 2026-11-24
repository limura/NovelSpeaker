from pathlib import Path
import subprocess,json
import argparse
a=argparse.ArgumentParser();a.add_argument('source',type=Path);a.add_argument('output',type=Path);args=a.parse_args();args.output.mkdir(parents=True,exist_ok=True)
s=(args.source/'src/ggml-metal/ggml-metal-device.m').read_text();body=s[s.index('// Cumulative API-level host ownership'):s.index('ggml_metal_buffer_t ggml_metal_buffer_init(')]
prefix='''#include <stdio.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <unistd.h>
#include <errno.h>
#undef TARGET_OS_OSX
#define TARGET_OS_OSX 0
#define GGML_LOG_ERROR(...) fprintf(stderr,__VA_ARGS__)
static int injected=0;static size_t captured_n,captured_a;
static int checked_memalign(void **p,size_t a,size_t n) {captured_n=n;captured_a=a;if(injected)return injected;if(n>65536)abort();return posix_memalign(p,a,n);}
#define posix_memalign checked_memalign
'''
suffix='''
int main(void) { long page=sysconf(_SC_PAGESIZE);if(page<=0)return 1;size_t a=(size_t)page;if((a&(a-1))||a%sizeof(void *))return 2;
void *p=ggml_metal_host_malloc(a,17,a);if(!p||captured_a!=a||captured_n!=a||(uintptr_t)p%a)return 3;free(p);
injected=ENOMEM;if(ggml_metal_host_malloc(a,17,a))return 4;
injected=EINVAL;if(ggml_metal_host_malloc(a,17,a))return 5;
if(ggml_metal_host_malloc(0,SIZE_MAX-3,a))return 6;
printf("PASS small-real-allocation ENOMEM EINVAL overflow page_size=%ld pointer_size=%zu\\n",page,sizeof(void *));return 0;}
'''
p=args.output/'host-failure-fixture.c';p.write_text(prefix+body+suffix)
subprocess.run(['xcrun','clang','-std=c11',str(p),'-o',str(p.with_suffix(''))],check=True)
r=subprocess.run([str(p.with_suffix(''))],capture_output=True,text=True);assert r.returncode==0,r.stderr
assert 'result=12' in r.stderr and 'result=22' in r.stderr and 'rounding_overflow=1' in r.stderr
(args.output/'host-failure-fixture.log').write_text(r.stdout+r.stderr)
print(r.stdout)
