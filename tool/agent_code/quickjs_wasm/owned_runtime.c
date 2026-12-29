/* Build-only WASM ABI for the existing agent/code module. No native app ABI.
 * QuickJS source is separately pinned and licensed in source_manifest.json.
 * Only the trusted worker may call these exports; never expose them to guests.
 */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <emscripten/emscripten.h>
#include "quickjs.h"
#include "guest_module_pins.h" /* Detached build output, not a shipped asset. */

extern int ub_control_checkpoint(int owner);
extern int ub_emit_rpc(int owner, int id, const char *tool, int tool_length,
                       const char *json, int json_length);

#define UB_MAX_RPC 50
#define UB_MAX_SOURCE_BYTES 160000
#define UB_MAX_RPC_BYTES (20 * 1024 * 1024)
/* Wire capacity includes declared file payloads; public presentation clips later. */
#define UB_MAX_REPLY_BYTES (32 * 1024 * 1024)

typedef struct { int id; JSValue resolve; JSValue reject; } PendingRpc;
static JSRuntime *runtime;
static JSContext *context;
static JSValue result;
static int owner_id, active_export, next_id, ever_created;
static volatile uint32_t checkpoint_count;
static PendingRpc pending[UB_MAX_RPC];
static char *reply;
static char *module_sources[UB_MODULE_COUNT];
static size_t module_lengths[UB_MODULE_COUNT];
static int installed_modules, abi_bootstrapped, request_started, user_started;
static volatile uint32_t timer_count;
static JSValue abi_namespace;
static JSModuleDef *abi_module;
static JSClassID arraybuffer_class;

static size_t reply_length;


/* Small SHA-256 verifier over actual installed bytes. Expected digests/names
 * are generated from the reviewed source manifest into this compiled module;
 * a transport cannot mint capability by declaring its own source hash. */
static uint32_t rotate(uint32_t x, int n) { return (x >> n) | (x << (32 - n)); }
static void sha_block(uint32_t h[8], const uint8_t block[64]) {
    static const uint32_t k[64] = {
        0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
        0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
        0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
        0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
        0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
        0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
        0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
        0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2};
    uint32_t w[64];
    for (int i=0;i<16;i++) w[i]=(uint32_t)block[i*4]<<24|(uint32_t)block[i*4+1]<<16|(uint32_t)block[i*4+2]<<8|block[i*4+3];
    for (int i=16;i<64;i++) w[i]=w[i-16]+(rotate(w[i-15],7)^rotate(w[i-15],18)^(w[i-15]>>3))+w[i-7]+(rotate(w[i-2],17)^rotate(w[i-2],19)^(w[i-2]>>10));
    uint32_t a=h[0],b=h[1],c=h[2],d=h[3],e=h[4],f=h[5],g=h[6],v=h[7];
    for (int i=0;i<64;i++) {
        uint32_t t=v+(rotate(e,6)^rotate(e,11)^rotate(e,25))+((e&f)^((~e)&g))+k[i]+w[i];
        uint32_t u=(rotate(a,2)^rotate(a,13)^rotate(a,22))+((a&b)^(a&c)^(b&c));
        v=g;g=f;f=e;e=d+t;d=c;c=b;b=a;a=t+u;
    }
    h[0]+=a;h[1]+=b;h[2]+=c;h[3]+=d;h[4]+=e;h[5]+=f;h[6]+=g;h[7]+=v;
}
static void sha256(const uint8_t *bytes, size_t length, uint8_t out[32]) {
    uint32_t h[8]={0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19};
    size_t offset=0;
    while (length-offset>=64) {sha_block(h,bytes+offset);offset+=64;}
    uint8_t tail[128]={0}; size_t remain=length-offset; memcpy(tail,bytes+offset,remain);tail[remain]=0x80;
    size_t end=remain<56?64:128; uint64_t bits=(uint64_t)length*8;
    for (int i=0;i<8;i++) tail[end-1-i]=(uint8_t)(bits>>(i*8));
    sha_block(h,tail); if (end==128) sha_block(h,tail+64);
    for (int i=0;i<8;i++) for (int j=0;j<4;j++) out[i*4+j]=(uint8_t)(h[i]>>(24-j*8));
}

static char *normalize_module(JSContext *ctx, const char *base, const char *name, void *opaque) {
    (void)base; (void)opaque;
    if (user_started) {JS_ThrowTypeError(ctx,"Guest imports are sealed");return NULL;}
    if (!strncmp(name,"./",2)) name+=2;
    for (int i=0;i<UB_MODULE_COUNT;i++) if (!strcmp(name,ub_module_pins[i].name)) return js_strdup(ctx,name);
    JS_ThrowTypeError(ctx,"Module unavailable");return NULL;
}
static JSModuleDef *load_module(JSContext *ctx, const char *name, void *opaque) {
    (void)opaque;
    if (user_started) {JS_ThrowTypeError(ctx,"Guest imports are sealed");return NULL;}
    for (int i=0;i<UB_MODULE_COUNT;i++) if (!strcmp(name,ub_module_pins[i].name) && module_sources[i]) {
        const char *suffix=!strcmp(name,"xlsx.full.min.js")?"\nexport {XLSX};":!strcmp(name,"stdlib.js")?"\nexport {UnboundCode};":"";
        size_t length=module_lengths[i]+strlen(suffix);
        char *source=js_malloc(ctx,length+1);
        if (!source) return NULL;
        memcpy(source,module_sources[i],module_lengths[i]);strcpy(source+module_lengths[i],suffix);
        JSValue compiled=JS_Eval(ctx,source,length,name,JS_EVAL_TYPE_MODULE|JS_EVAL_FLAG_COMPILE_ONLY);
        js_free(ctx,source);
        if (JS_IsException(compiled)) return NULL;
        JSModuleDef *module=JS_VALUE_GET_PTR(compiled);
        if (!strcmp(name,"guest_module_bootstrap.js")) abi_module=module;
        JS_FreeValue(ctx,compiled);
        return module;
    }
    JS_ThrowTypeError(ctx,"Module unavailable");return NULL;
}
static JSValue clock_now(JSContext *ctx, JSValueConst self, int argc, JSValueConst *argv) {
    (void)self;(void)argc;(void)argv;return JS_NewFloat64(ctx,emscripten_get_now());
}
static JSValue set_timer_count(JSContext *ctx, JSValueConst self, int argc, JSValueConst *argv) {
    (void)self;int count;
    if (argc!=1 || JS_ToInt32(ctx,&count,argv[0])<0 || count<0 || count>128) return JS_ThrowTypeError(ctx,"Timer count refused");
    timer_count=(uint32_t)count;return JS_UNDEFINED;
}
static JSValue begin_user(JSContext *ctx, JSValueConst self, int argc, JSValueConst *argv) {
    (void)self;(void)argc;(void)argv;
    if (!request_started || user_started) return JS_ThrowTypeError(ctx,"Guest admission refused");
    user_started=1;return JS_UNDEFINED;
}
static JSValue detach_buffers(JSContext *ctx, JSValueConst self, int argc, JSValueConst *argv) {
    (void)self;
    if (argc!=1 || JS_IsArray(ctx,argv[0])!=1) return JS_ThrowTypeError(ctx,"Transfer refused");
    JSValue size=JS_GetPropertyStr(ctx,argv[0],"length");uint32_t count;
    int bad=JS_ToUint32(ctx,&count,size)<0;JS_FreeValue(ctx,size);
    if (bad || count>128) return JS_ThrowTypeError(ctx,"Transfer bound");
    JSValue buffers[128];uint32_t acquired=0;
    for (;acquired<count;acquired++) {
        buffers[acquired]=JS_GetPropertyUint32(ctx,argv[0],acquired);
        if (JS_IsException(buffers[acquired]) || JS_GetClassID(buffers[acquired])!=arraybuffer_class) break;
        size_t length;JS_GetArrayBuffer(ctx,&length,buffers[acquired]);
        if (JS_HasException(ctx)) {
            JSValue exception=JS_GetException(ctx);JS_FreeValue(ctx,exception);
            break;
        }
        for (uint32_t j=0;j<acquired;j++) if (JS_VALUE_GET_PTR(buffers[j])==JS_VALUE_GET_PTR(buffers[acquired])) {bad=1;break;}
        if (bad) break;
    }
    if (acquired!=count) {
        // No source detached until the COMPLETE exact transfer list validates.
        if (acquired<count) JS_FreeValue(ctx,buffers[acquired]);
        for (uint32_t j=0;j<acquired;j++) JS_FreeValue(ctx,buffers[j]);
        return JS_ThrowTypeError(ctx,"Transfer refused");
    }
    for (uint32_t j=0;j<count;j++) {JS_DetachArrayBuffer(ctx,buffers[j]);JS_FreeValue(ctx,buffers[j]);}
    return JS_UNDEFINED;
}
static JSValue call_abi(const char *name, int argc, JSValueConst *argv) {
    JSValue function=JS_GetPropertyStr(context,abi_namespace,name);
    JSValue value=JS_Call(context,function,JS_UNDEFINED,argc,argv);JS_FreeValue(context,function);return value;
}

static int interrupt(JSRuntime *rt, void *opaque) {
    (void)rt;
    checkpoint_count++;
    return ub_control_checkpoint((int)(intptr_t)opaque);
}

static void clear_reply(void) {
    free(reply); reply = NULL; reply_length = 0;
}

static int save_json(JSValueConst value) {
    JSValue json = JS_JSONStringify(context, value, JS_UNDEFINED, JS_UNDEFINED);
    if (JS_IsException(json)) return -1;
    if (JS_IsUndefined(json)) { JS_FreeValue(context, json); json = JS_NewString(context, "null"); }
    size_t length;
    const char *text = JS_ToCStringLen(context, &length, json);
    JS_FreeValue(context, json);
    if (!text || length > UB_MAX_REPLY_BYTES) { if (text) JS_FreeCString(context, text); return -1; }
    clear_reply();
    reply = malloc(length + 1);
    if (!reply) { JS_FreeCString(context, text); return -1; }
    memcpy(reply, text, length); reply[length] = 0; reply_length = length;
    JS_FreeCString(context, text);
    return 0;
}

static JSValue rpc(JSContext *ctx, JSValueConst this_value, int argc, JSValueConst *argv) {
    (void)this_value;
    if (argc != 2 || next_id >= UB_MAX_RPC) return JS_ThrowTypeError(ctx, "RPC admission refused");
    size_t tool_length;
    const char *tool = JS_ToCStringLen(ctx, &tool_length, argv[0]);
    if (!tool || !tool_length || tool_length > 128) {
        if (tool) JS_FreeCString(ctx, tool);
        return JS_ThrowTypeError(ctx, "Invalid RPC name");
    }
    JSValue json = JS_JSONStringify(ctx, argv[1], JS_UNDEFINED, JS_UNDEFINED);
    if (JS_IsException(json)) { JS_FreeCString(ctx, tool); return json; }
    size_t length;
    const char *text = JS_ToCStringLen(ctx, &length, json);
    JS_FreeValue(ctx, json);
    if (!text || length > UB_MAX_RPC_BYTES) {
        if (text) JS_FreeCString(ctx, text);
        JS_FreeCString(ctx, tool);
        return JS_ThrowTypeError(ctx, "RPC payload bound");
    }
    /* String conversion can execute guest code; recheck admission afterwards. */
    if (next_id >= UB_MAX_RPC) {
        JS_FreeCString(ctx, text); JS_FreeCString(ctx, tool);
        return JS_ThrowTypeError(ctx, "RPC admission refused");
    }
    JSValue resolving[2];
    JSValue promise = JS_NewPromiseCapability(ctx, resolving);
    if (JS_IsException(promise)) { JS_FreeCString(ctx, text); JS_FreeCString(ctx, tool); return promise; }
    int slot = next_id++;
    pending[slot] = (PendingRpc){ slot + 1, resolving[0], resolving[1] };
    int admitted = ub_emit_rpc(owner_id, slot + 1, tool, (int)tool_length, text, (int)length);
    JS_FreeCString(ctx, text); JS_FreeCString(ctx, tool);
    if (!admitted) {
        JSValue reason = JS_NewString(ctx, "RPC owner refused");
        JSValue ignored = JS_Call(ctx, resolving[1], JS_UNDEFINED, 1, &reason);
        JS_FreeValue(ctx, ignored); JS_FreeValue(ctx, reason);
        JS_FreeValue(ctx, pending[slot].resolve); JS_FreeValue(ctx, pending[slot].reject);
        pending[slot].id = 0;
    }
    return promise;
}

EMSCRIPTEN_KEEPALIVE int ubq_create(int owner, size_t heap_limit, size_t stack_limit) {
    if (runtime || ever_created || owner <= 0 || heap_limit < 1024 * 1024 || heap_limit > 128 * 1024 * 1024 ||
        stack_limit < 65536 || stack_limit > 262144) return -1;
    runtime = JS_NewRuntime();
    if (!runtime) return -1;
    JS_SetMemoryLimit(runtime, heap_limit);
    JS_SetMaxStackSize(runtime, stack_limit);
    JS_SetCanBlock(runtime, 0);
    JS_SetInterruptHandler(runtime, interrupt, (void *)(intptr_t)owner);
    context = JS_NewContext(runtime);
    if (!context) { JS_FreeRuntime(runtime); runtime = NULL; return -1; }
    result = JS_UNDEFINED; abi_namespace = JS_UNDEFINED; abi_module = NULL; timer_count = 0;
    JSValue buffer = JS_NewArrayBufferCopy(context, NULL, 0);
    arraybuffer_class = JS_GetClassID(buffer); JS_FreeValue(context, buffer);
    JS_SetModuleLoaderFunc(runtime, normalize_module, load_module, NULL);
    owner_id = owner; next_id = 0; active_export = 0; checkpoint_count = 0;
    memset(pending, 0, sizeof(pending));
    JSValue global = JS_GetGlobalObject(context);
    if (JS_SetPropertyStr(context, global, "__ub_rpc", JS_NewCFunction(context, rpc, "__ub_rpc", 2)) < 0) {
        JS_FreeValue(context, global); JS_FreeContext(context); JS_FreeRuntime(runtime);
        context = NULL; runtime = NULL; return -1;
    }
    JS_FreeValue(context, global);
    ever_created = 1;
    return 0;
}


/* Exact slot/name/hash registry; installation is impossible after bootstrap. */
EMSCRIPTEN_KEEPALIVE int ubq_install_module(int slot, const char *source, size_t length) {
    if (!context || active_export || abi_bootstrapped || slot<0 || slot>=UB_MODULE_COUNT ||
        module_sources[slot] || !source || length!=ub_module_pins[slot].length) return -1;
    uint8_t digest[32];sha256((const uint8_t *)source,length,digest);
    if (memcmp(digest,ub_module_pins[slot].digest,32)) return -1;
    char *copy=js_malloc(context,length+1);if (!copy) return -1;
    memcpy(copy,source,length);copy[length]=0;module_sources[slot]=copy;module_lengths[slot]=length;installed_modules++;
    return 0;
}
EMSCRIPTEN_KEEPALIVE int ubq_bootstrap(void) {
    if (!context || active_export || abi_bootstrapped || installed_modules!=UB_MODULE_COUNT) return -1;
    active_export=1;abi_bootstrapped=1;
    JSValue global=JS_GetGlobalObject(context);
    int failed=JS_SetPropertyStr(context,global,"__ub_clock",JS_NewCFunction(context,clock_now,"clock",0))<0 ||
      JS_SetPropertyStr(context,global,"__ub_timer_count",JS_NewCFunction(context,set_timer_count,"timerCount",1))<0 ||
      JS_SetPropertyStr(context,global,"__ub_detach",JS_NewCFunction(context,detach_buffers,"detach",1))<0 ||
      JS_SetPropertyStr(context,global,"__ub_begin_user",JS_NewCFunction(context,begin_user,"begin",0))<0;
    JS_FreeValue(context,global);
    if (failed) {active_export=0;return -1;}
    const char *entry="import 'guest_module_bootstrap.js';";
    JS_FreeValue(context,result);
    result=JS_Eval(context,entry,strlen(entry),"bootstrap.mjs",JS_EVAL_TYPE_MODULE);
    if (abi_module) abi_namespace=JS_GetModuleNamespace(context,abi_module);
    active_export=0;
    return JS_IsException(result) || !abi_module ? -1 : 0;
}
EMSCRIPTEN_KEEPALIVE const char *ubq_profile(void) {return abi_bootstrapped?UB_GUEST_PROFILE_DIGEST:NULL;}
EMSCRIPTEN_KEEPALIVE const volatile uint32_t *ubq_timer_counter(void) {return &timer_count;}
EMSCRIPTEN_KEEPALIVE int ubq_run_request(const char *json, size_t length) {
    if (!context || active_export || !abi_bootstrapped || request_started || !json || length>UB_MAX_REPLY_BYTES) return -1;
    active_export=1;request_started=1;
    JSValue request=JS_ParseJSON(context,json,length,"request.json");
    if (JS_IsException(request)) {active_export=0;return -1;}
    JS_FreeValue(context,result);result=call_abi("runRequest",1,&request);JS_FreeValue(context,request);
    active_export=0;return JS_IsException(result)?-1:0;
}
EMSCRIPTEN_KEEPALIVE int ubq_timer_delay(void) {
    if (!context || active_export || !abi_bootstrapped) return -1;
    active_export=1;JSValue value=call_abi("timerDelay",0,NULL);int delay=-2;
    if (!JS_IsException(value)) JS_ToInt32(context,&delay,value);
    JS_FreeValue(context,value);active_export=0;return delay;
}
EMSCRIPTEN_KEEPALIVE int ubq_tick_timers(void) {
    if (!context || active_export || !abi_bootstrapped) return -1;
    active_export=1;JSValue value=call_abi("tickTimers",0,NULL);int failed=JS_IsException(value);
    JS_FreeValue(context,value);active_export=0;return failed?-1:0;
}

/* Caller passes guest source; it is evaluated only inside the interpreter. */
EMSCRIPTEN_KEEPALIVE int ubq_eval(const char *source, size_t length) {
    if (!context || active_export || abi_bootstrapped || !source || length > UB_MAX_SOURCE_BYTES) return -1;
    active_export = 1;
    JS_FreeValue(context, result);
    result = JS_Eval(context, source, length, "cell.js", JS_EVAL_TYPE_GLOBAL);
    active_export = 0;
    return JS_IsException(result) ? -1 : 0;
}

/* Exactly one guest job per export; the trusted pump owns the whole queue. */
EMSCRIPTEN_KEEPALIVE int ubq_pump(void) {
    if (!runtime || active_export) return -1;
    active_export = 1;
    JSContext *job_context = NULL;
    int outcome = JS_ExecutePendingJob(runtime, &job_context);
    active_export = 0;
    return outcome;
}

EMSCRIPTEN_KEEPALIVE int ubq_has_job(void) {
    if (!runtime || active_export) return -1;
    return JS_IsJobPending(runtime);
}

EMSCRIPTEN_KEEPALIVE int ubq_deliver_rpc(int id, const char *json, size_t length, int rejected) {
    if (!context || active_export || id < 1 || id > next_id || !json || length > UB_MAX_RPC_BYTES) return -1;
    PendingRpc *call = &pending[id - 1];
    if (call->id != id) return -1;
    active_export = 1;
    JSValue value = JS_ParseJSON(context, json, length, "rpc.json");
    if (JS_IsException(value)) { active_export = 0; return -1; }
    JSValue outcome = JS_Call(context, rejected ? call->reject : call->resolve, JS_UNDEFINED, 1, &value);
    JS_FreeValue(context, value);
    int failed = JS_IsException(outcome);
    JS_FreeValue(context, outcome);
    JS_FreeValue(context, call->resolve); JS_FreeValue(context, call->reject); call->id = 0;
    active_export = 0;
    return failed ? -1 : 0;
}

/* 0=pending, 1=fulfilled/non-Promise, -1=rejected/exception/invalid. */
EMSCRIPTEN_KEEPALIVE int ubq_settle(void) {
    if (!context || active_export || JS_IsException(result)) return -1;
    active_export = 1;
    JSPromiseStateEnum state = JS_PromiseState(context, result);
    int outcome;
    if (state == JS_PROMISE_PENDING) outcome = 0;
    else if (state == JS_PROMISE_REJECTED) outcome = -1;
    else {
        JSValue value = state == JS_PROMISE_FULFILLED ? JS_PromiseResult(context, result) : JS_DupValue(context, result);
        outcome = save_json(value) == 0 ? 1 : -1;
        JS_FreeValue(context, value);
    }
    active_export = 0;
    return outcome;
}

EMSCRIPTEN_KEEPALIVE const char *ubq_reply(void) { return reply; }
EMSCRIPTEN_KEEPALIVE size_t ubq_reply_length(void) { return reply_length; }

/* Cooperative guest-capability retirement; not a browser/native thread receipt. */
EMSCRIPTEN_KEEPALIVE int ubq_destroy(void) {
    if (!runtime || active_export) return -1;
    JS_SetInterruptHandler(runtime, NULL, NULL);
    for (int i = 0; i < next_id; ++i) if (pending[i].id) {
        JS_FreeValue(context, pending[i].resolve); JS_FreeValue(context, pending[i].reject);
        pending[i].id = 0;
    }
    JS_FreeValue(context, result); result = JS_UNDEFINED;
    JS_FreeValue(context, abi_namespace); abi_namespace = JS_UNDEFINED;
    for (int i=0;i<UB_MODULE_COUNT;i++) {js_free(context,module_sources[i]);module_sources[i]=NULL;}
    timer_count=0;
    JS_FreeContext(context); JS_FreeRuntime(runtime);
    context = NULL; runtime = NULL; owner_id = next_id = 0; clear_reply();
    return 0;
}

/* Data-only counter: capture address before eval, never reenter a parked VM. */
EMSCRIPTEN_KEEPALIVE const volatile uint32_t *ubq_checkpoint_counter(void) { return &checkpoint_count; }
