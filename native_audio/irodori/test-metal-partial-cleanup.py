#!/usr/bin/env python3
"""Red/green bounded 1 MiB fixture of actual ggml iOS host/init/free code.
Metal/residency APIs are stubs. No real GPU, model, OS OOM, or product counters.
The source checkout is read only; upstream text is obtained with git show HEAD.
"""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("source", type=Path)
parser.add_argument("output", type=Path)
a = parser.parse_args()
a.output.mkdir(parents=True, exist_ok=True)

PREFIX = r'''#import <Foundation/Foundation.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <unistd.h>
#include <errno.h>
#undef TARGET_OS_OSX
#define TARGET_OS_OSX 0
#define GGML_LOG_ERROR(...) fprintf(stderr,__VA_ARGS__)
static void * host_pointers[256]; static size_t host_sizes[256]; static int host_count;
static id live_objects[256]; static int object_count;
static size_t live_host_bytes;
static bool fail_host, fail_metal, fail_residency;
@interface FakeResource: NSObject @end
@implementation FakeResource
- (instancetype)init { if((self=[super init])) live_objects[object_count++]=self; return self; }
- (void)dealloc { for(int i=0;i<object_count;i++) if(live_objects[i]==self) { live_objects[i]=live_objects[--object_count];break; } [super dealloc]; }
@end
@interface FakeMetalDevice: NSObject
- (id)newBufferWithBytesNoCopy:(void *)pointer length:(NSUInteger)length options:(NSUInteger)options deallocator:(id)deallocator;
- (id)newBufferWithLength:(NSUInteger)length options:(NSUInteger)options;
@end
@implementation FakeMetalDevice
- (id)newBufferWithBytesNoCopy:(void *)pointer length:(NSUInteger)length options:(NSUInteger)options deallocator:(id)deallocator { return fail_metal ? nil : [FakeResource new]; }
- (id)newBufferWithLength:(NSUInteger)length options:(NSUInteger)options { return fail_metal ? nil : [FakeResource new]; }
@end
struct ggml_metal_device_props { bool use_shared_buffers; bool use_residency_sets; };
struct ggml_metal_device { struct ggml_metal_device_props props; atomic_uintptr_t addr_virt; FakeMetalDevice * mtl_device; };
typedef struct ggml_metal_device * ggml_metal_device_t;
struct ggml_metal_buffer { ggml_metal_device_t dev; void *all_data; size_t all_size; bool is_shared; bool owned; int n_buffers; struct {void *data;size_t size;id metal;} buffers[64]; bool use_residency_sets; id rset; };
typedef struct ggml_metal_buffer * ggml_metal_buffer_t;
enum { MTLResourceStorageModeShared=0, MTLResourceStorageModePrivate=1 };
static int fixture_memalign(void **output, size_t alignment, size_t bytes) {
 if(fail_host) { *output=NULL;return ENOMEM; }
 int result=posix_memalign(output,alignment,bytes);
 if(!result) { host_pointers[host_count]=*output; host_sizes[host_count++]=bytes; live_host_bytes+=bytes; }
 return result;
}
static void fixture_free(void *pointer) {
 for(int i=0;i<host_count;i++) if(host_pointers[i]==pointer) { live_host_bytes-=host_sizes[i]; --host_count; host_pointers[i]=host_pointers[host_count]; host_sizes[i]=host_sizes[host_count];break; }
 free(pointer);
}
#define posix_memalign fixture_memalign
#define free fixture_free
static const struct ggml_metal_device_props * ggml_metal_device_get_props(ggml_metal_device_t dev) { return &dev->props; }
static bool ggml_metal_buffer_rset_init(ggml_metal_buffer_t buffer) { buffer->rset=buffer->use_residency_sets ? [FakeResource new] : nil;return !fail_residency; }
static void ggml_metal_buffer_rset_free(ggml_metal_buffer_t buffer) { [buffer->rset release];buffer->rset=nil; }
static void ggml_metal_device_rsets_add(ggml_metal_device_t dev,id rset) {}
static void ggml_metal_device_rsets_rm(ggml_metal_device_t dev,id rset) {}
void ggml_metal_buffer_free(ggml_metal_buffer_t buffer);
'''

SUFFIX = r'''
static void finish_case(void) {
    while(object_count) [live_objects[object_count-1] release];
    while(host_count) fixture_free(host_pointers[host_count-1]);
}
static bool run_case(const char *name, ggml_metal_device_t dev,
                     bool host, bool metal, bool residency, bool shared, int repeat) {
    fail_host=host; fail_metal=metal; fail_residency=residency;
    bool returns_ok=true;
    for(int i=0;i<repeat;i++) {
        ggml_metal_buffer_t buffer=ggml_metal_buffer_init(dev,1048576,shared);
        bool expect_null=host || metal || residency;
        returns_ok &= expect_null ? buffer==NULL : buffer!=NULL;
        if(buffer) ggml_metal_buffer_free(buffer);
    }
    bool okay=returns_ok && live_host_bytes==0 && host_count==0 && object_count==0;
    printf("{\"case\":\"%s\",\"host_bytes_unreleased\":%zu,\"metal_or_residency_objects_unreleased\":%d,\"return_contract_ok\":%s,\"passed\":%s}\n",
           name,live_host_bytes,object_count,returns_ok?"true":"false",okay?"true":"false");
    finish_case(); return okay;
}
int main(void) { @autoreleasepool {
    struct ggml_metal_device dev={.props={true,true},.mtl_device=[FakeMetalDevice new]};
    atomic_init(&dev.addr_virt,4096);
    bool okay=true;
    okay &= run_case("host_allocation_failure",&dev,true,false,false,true,1);
    okay &= run_case("three_retries_host_failure",&dev,true,false,false,true,3);
    okay &= run_case("metal_failure_after_shared_host_success",&dev,false,true,false,true,1);
    okay &= run_case("three_retries_metal_failure",&dev,false,true,false,true,3);
    okay &= run_case("residency_failure_after_buffer_success",&dev,false,false,true,true,1);
    okay &= run_case("three_retries_residency_failure",&dev,false,false,true,true,3);
    okay &= run_case("private_buffer_metal_failure",&dev,false,true,false,false,1);
    okay &= run_case("private_buffer_residency_failure",&dev,false,false,true,false,1);
    okay &= run_case("shared_success_then_normal_free",&dev,false,false,false,true,1);
    okay &= run_case("private_success_then_normal_free",&dev,false,false,false,false,1);
    [dev.mtl_device release]; return okay?0:1;
} }
'''

name = "src/ggml-metal/ggml-metal-device.m"
patched = (a.source / name).read_text()
upstream = subprocess.check_output(["git", "-C", str(a.source), "show", "HEAD:" + name], text=True)

def extract(source):
    host = source[source.index("static void * ggml_metal_host_malloc("):source.index("ggml_metal_buffer_t ggml_metal_buffer_init(")]
    init = source[source.index("ggml_metal_buffer_t ggml_metal_buffer_init("):source.index("ggml_metal_buffer_t ggml_metal_buffer_map(")]
    free = source[source.index("void ggml_metal_buffer_free("):source.index("void * ggml_metal_buffer_get_base(")]
    return host + init + free

def check(label, source):
    file = a.output / (label + ".m")
    binary = a.output / label
    file.write_text(PREFIX + extract(source) + SUFFIX)
    subprocess.run(["xcrun", "clang", "-std=gnu11", "-fno-objc-arc", "-framework", "Foundation", str(file), "-o", str(binary)], check=True)
    result = subprocess.run([str(binary)], text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    (a.output / (label + ".log")).write_text(result.stdout)
    cases = [json.loads(line) for line in result.stdout.splitlines() if line.startswith("{")]
    return {"exit": result.returncode, "source_sha256": hashlib.sha256(source.encode()).hexdigest(), "cases": cases}

red = check("upstream", upstream)
green = check("patched", patched)
expected_failures = {"metal_failure_after_shared_host_success", "three_retries_metal_failure",
                     "residency_failure_after_buffer_success", "three_retries_residency_failure",
                     "private_buffer_residency_failure"}
observed_failures = {case["case"] for case in red["cases"] if not case["passed"]}
passed = (red["exit"] != 0 and observed_failures == expected_failures
          and len(red["cases"]) == 10 and all(case["return_contract_ok"] for case in red["cases"])
          and green["exit"] == 0 and len(green["cases"]) == 10
          and all(case["passed"] for case in green["cases"]))
report = {"passed": passed, "upstream": red, "patched": green,
          "scope": "actual host/init/free functions; stub Metal/residency; no GPU or OS OOM"}
(a.output / "result.json").write_text(json.dumps(report, indent=2) + "\n")
print(json.dumps({"passed": passed, "upstream_exit": red["exit"], "patched_exit": green["exit"], "cases": 10}))
raise SystemExit(0 if passed else 1)
