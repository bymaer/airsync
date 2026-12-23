// Tiny relaxed atomics shared between the UI thread and the real-time IO thread.
#include <stdint.h>
#include <string.h>

static inline int64_t as_load64(const int64_t *p) { return __atomic_load_n(p, __ATOMIC_RELAXED); }
static inline void as_store64(int64_t *p, int64_t v) { __atomic_store_n(p, v, __ATOMIC_RELAXED); }

static inline float as_loadf(const float *p) {
    uint32_t b = __atomic_load_n((const uint32_t *)p, __ATOMIC_RELAXED); float f; memcpy(&f, &b, 4); return f;
}
static inline void as_storef(float *p, float v) {
    uint32_t b; memcpy(&b, &v, 4); __atomic_store_n((uint32_t *)p, b, __ATOMIC_RELAXED);
}
static inline float as_exchangef(float *p, float v) {
    uint32_t b; memcpy(&b, &v, 4);
    uint32_t o = __atomic_exchange_n((uint32_t *)p, b, __ATOMIC_RELAXED); float f; memcpy(&f, &o, 4); return f;
}

#include <stdlib.h>
#include <math.h>
// One producer (Core Audio), one consumer (AVPlayer feeder).
#define AS_CAP 262144
typedef struct { uint32_t head, tail, dropped; float pcm[AS_CAP*2]; } ASQueue;
static inline ASQueue *as_make(void) {return calloc(1,sizeof(ASQueue));}
static inline uint32_t as_drops(ASQueue *q) {return __atomic_load_n(&q->dropped,__ATOMIC_RELAXED);}
static inline int16_t as_sample(float v){return (int16_t)(32767*fminf(1,fmaxf(-1,v)));}
static inline void as_push(ASQueue *q,float l,float r){
    uint32_t h=__atomic_load_n(&q->head,__ATOMIC_RELAXED),t=__atomic_load_n(&q->tail,__ATOMIC_ACQUIRE);
    if(h-t>=AS_CAP){__atomic_fetch_add(&q->dropped,1,__ATOMIC_RELAXED);return;}
    uint32_t i=2*(h%AS_CAP);
    q->pcm[i]=l; q->pcm[i+1]=r;
    __atomic_store_n(&q->head,h+1,__ATOMIC_RELEASE);
}
// Keep original float samples until conversion on the consumer thread.
// The 16-bit path retains the previous quantizer. WAV uses packed little-endian PCM.
// Consumer-only low shelf. Smooth gain changes and link the two channels
// during peak limiting so transients do not move the stereo image.
typedef struct { float left, right, amount, reduction; } ASBass;
static inline void as_bass(ASBass *b,float *pair,float pole,float smooth,float release,float target){
    float l=isfinite(pair[0])?pair[0]:0, r=isfinite(pair[1])?pair[1]:0;
    b->amount += (target-b->amount)*smooth;
    float dl=(l-b->left)*pole, dr=(r-b->right)*pole;
    float lowL=b->left+dl, lowR=b->right+dr;
    b->left=lowL+dl; b->right=lowR+dr;
    l+=lowL*b->amount; r+=lowR*b->amount;
    float peak=fmaxf(fabsf(l),fabsf(r));
    // Fade the safety margin out too, so full-scale material can reach bypass.
    float ceiling=1-0.01f*fminf(1,10*b->amount);
    b->reduction=fmaxf(b->reduction*release,peak>ceiling?1-ceiling/peak:0);
    pair[0]=l*(1-b->reduction); pair[1]=r*(1-b->reduction);
}
static inline uint32_t as_encode_eq(ASQueue *q,uint8_t *out,uint32_t cap,int bits,uint32_t *peak,ASBass *b,int rate,float db){
    uint32_t t=__atomic_load_n(&q->tail,__ATOMIC_RELAXED),h=__atomic_load_n(&q->head,__ATOMIC_ACQUIRE);
    uint32_t n=h-t;
    if(n>cap)n=cap;
    if(n && b && (db>0 || b->amount>0 || b->reduction>0)){
        float k=tanf(3.14159265f*120/rate), pole=k/(1+k);
        float target=powf(10,fminf(6,fmaxf(0,db))/20)-1;
        float smooth=1-expf(-1/(0.015f*rate)), release=expf(-1/(0.10f*rate));
        // These slots remain owned by the consumer until tail is published.
        for(uint32_t i=0;i<n;i++){
            as_bass(b,&q->pcm[2*((t+i)%AS_CAP)],pole,smooth,release,target);
            if(target==0 && b->amount<0.00001f && b->reduction<0.00001f){
                memset(b,0,sizeof(*b)); break;
            }
        }
    }
    uint32_t p=0;
    for(uint32_t i=0;i<2*n;i++){
        float f=q->pcm[(2*t+i)%(AS_CAP*2)];
        int32_t v;
        if(bits==24){
            f=isfinite(f)?f:0;
            v=(int32_t)lrintf(fminf(8388607.f,fmaxf(-8388608.f,f*8388608.f)));
        }else v=as_sample(f);
        uint32_t a=(uint32_t)abs(v);
        if(a>p)p=a;
        uint32_t u=(uint32_t)v;
        *out++=(uint8_t)u;
        *out++=(uint8_t)(u>>8);
        if(bits==24)*out++=(uint8_t)(u>>16);
    }
    *peak=p;
    __atomic_store_n(&q->tail,t+n,__ATOMIC_RELEASE);
    return n;
}

static inline uint32_t as_encode(ASQueue *q,uint8_t *out,uint32_t cap,int bits,uint32_t *peak){
    return as_encode_eq(q,out,cap,bits,peak,NULL,0,0);
}
